import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:ffmpeg_kit_flutter_new/ffmpeg_kit.dart';
import 'package:ffmpeg_kit_flutter_new/return_code.dart';
import 'package:flutter/foundation.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../models/browser_item.dart';
import '../models/playback_settings.dart';
import '../utils/cache_key_utils.dart';
import 'app_logger.dart';
import 'smb2_avio_service.dart';
import 'smb_stream_proxy.dart';

part 'seek_preview_cache.dart';
part 'seek_preview_workers.dart';

class SeekPreviewDebugStats {
  final String status;
  final SeekPreviewQuality quality;
  final SeekPreviewLevel level;
  final String activeEngineLabel;
  final int avioExtractedFrames;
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
  final String spriteStatus;
  final List<String> logs;

  const SeekPreviewDebugStats({
    this.status = '空闲',
    this.quality = SeekPreviewQuality.performance,
    this.level = SeekPreviewLevel.aggressive,
    this.activeEngineLabel = '-',
    this.avioExtractedFrames = 0,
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
    this.spriteStatus = '-',
    this.logs = const [],
  });
}

/// 在后台 Isolate 中将多张预览帧合并编码为单张 Sprite Sheet JPEG。
Map<String, dynamic>? _encodeSpriteSheetInIsolate(Map<String, dynamic> req) {
  final indices = (req['indices'] as List).cast<int>();
  final rawFrames = (req['frames'] as List).cast<Uint8List>();
  final quality = (req['quality'] as int?) ?? 82;
  if (indices.isEmpty || indices.length != rawFrames.length) return null;

  final decodedTiles = <(int, img.Image)>[];
  int tileW = 0;
  int tileH = 0;
  for (int i = 0; i < indices.length; i++) {
    final decoded = img.decodeImage(rawFrames[i]);
    if (decoded == null || decoded.width <= 0 || decoded.height <= 0) {
      continue;
    }
    if (tileW == 0 || tileH == 0) {
      tileW = decoded.width;
      tileH = decoded.height;
    }
    final normalized = (decoded.width == tileW && decoded.height == tileH)
        ? decoded
        : img.copyResize(
            decoded,
            width: tileW,
            height: tileH,
            interpolation: img.Interpolation.linear,
          );
    decodedTiles.add((indices[i], normalized));
  }
  if (decodedTiles.isEmpty || tileW <= 0 || tileH <= 0) return null;

  final count = decodedTiles.length;
  final cols = min(20, max(1, sqrt(count).ceil()));
  final rows = (count / cols).ceil();
  final sheet = img.Image(width: cols * tileW, height: rows * tileH);
  final slots = <int>[];

  for (int slot = 0; slot < count; slot++) {
    final (idx, tile) = decodedTiles[slot];
    final col = slot % cols;
    final row = slot ~/ cols;
    img.compositeImage(sheet, tile, dstX: col * tileW, dstY: row * tileH);
    slots.add(idx);
  }

  final jpeg = Uint8List.fromList(img.encodeJpg(sheet, quality: quality));
  return {
    'jpeg': jpeg,
    'cols': cols,
    'rows': rows,
    'tileW': tileW,
    'tileH': tileH,
    'slots': slots,
  };
}

Future<Map<String, dynamic>?> _runEncodeSpriteSheet(Map<String, dynamic> req) {
  return Isolate.run(() => _encodeSpriteSheetInIsolate(req));
}

Future<Map<int, Uint8List>> _runDecodeSpriteSheet(Map<String, dynamic> req) {
  return Isolate.run(() => _decodeSpriteSheetInIsolate(req));
}

/// 在后台 Isolate 中将本地持久化 Sprite Sheet 切分还原为逐帧 JPEG 字节。
Map<int, Uint8List> _decodeSpriteSheetInIsolate(Map<String, dynamic> req) {
  final sheetBytes = req['bytes'] as Uint8List;
  final cols = req['cols'] as int;
  final rows = req['rows'] as int;
  final tileW = req['tileW'] as int;
  final tileH = req['tileH'] as int;
  final slots = (req['slots'] as List).cast<int>();
  final totalFrames = req['totalFrames'] as int;

  final result = <int, Uint8List>{};
  if (cols <= 0 || rows <= 0 || tileW <= 0 || tileH <= 0 || slots.isEmpty) {
    return result;
  }

  final sheet = img.decodeImage(sheetBytes);
  if (sheet == null) return result;

  for (int slot = 0; slot < slots.length; slot++) {
    final idx = slots[slot];
    if (idx < 0 || idx >= totalFrames) continue;
    final col = slot % cols;
    final row = slot ~/ cols;
    final x = col * tileW;
    final y = row * tileH;
    if (x + tileW > sheet.width || y + tileH > sheet.height) continue;
    final tile = img.copyCrop(sheet, x: x, y: y, width: tileW, height: tileH);
    final jpg = Uint8List.fromList(img.encodeJpg(tile, quality: 85));
    if (jpg.length > 300) {
      result[idx] = jpg;
    }
  }
  return result;
}

/// 进度条拖动预览服务（长边 240p 内存缓存 + Sprite Sheet 异步原子持久化）。
/// SMB 视频统一使用 NDK libsmb2 + FFmpeg 自定义 AVIO 抽帧；
/// 本地与 WebDAV 视频使用 FFmpegKit。批量生成阶段仅用于非 SMB 来源。
class SeekPreviewService {
  SeekPreviewService._();

  static final SeekPreviewService instance = SeekPreviewService._();

  static const String _cacheFolderName = 'seek_preview_cache';
  static const String _manifestFileName = 'manifest.json';
  static const String _spriteFileName = 'sprite.jpg';

  final ValueNotifier<SeekPreviewDebugStats> debugStats = ValueNotifier(
    const SeekPreviewDebugStats(),
  );

  int _sessionId = 0;
  BrowserItem? _activeSmbItem;
  int _activeSmbWorkerCount = 0;
  bool _running = false;
  bool _pausedForBuffering = false;

  double _intervalSec = 1.0;
  int _totalFrames = 0;
  int _durationMs = 0;
  SeekPreviewQuality _currentQuality = SeekPreviewQuality.performance;
  SeekPreviewLevel _currentLevel = SeekPreviewLevel.aggressive;

  Directory? _activeVideoDir;
  String? _activeItemName;
  Map<String, dynamic>? _activeManifestMeta;
  bool _dirtyForSpriteSheet = false;
  String? _lastPersistDirPath;
  String _spriteStatusText = '-';

  int _diskLoadedCount = 0;
  int _generatedCount = 0;
  int _avioExtractedCount = 0;
  String _activeEngineLabel = '-';
  int _memoryBytes = 0;
  int _totalExtractMs = 0;
  int _lastFrameMs = 0;
  int _extractStartMs = 0;
  String _statusText = '空闲';
  final List<String> _recentLogs = [];

  static const int _maxFrameRetries = 8;
  final Map<int, Uint8List> _memFrames = {};
  final Map<int, int> _slotKeyframePtsMs = {};
  final Map<int, int> _frameRetryCounts = {};
  final Map<int, int> _frameRetryTargetMs = {};
  final Map<int, int> _frameForwardHops = {};
  final Map<int, int> _frameBackwardHops = {};
  final Map<int, bool> _frameShiftBackward = {};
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
        ? max(
            0.1,
            (DateTime.now().millisecondsSinceEpoch - _extractStartMs) / 1000.0,
          )
        : 0.0;
    final fps = (_generatedCount > 0 && elapsedSec > 0)
        ? _generatedCount / elapsedSec
        : 0.0;
    final avgMs = _generatedCount > 0 ? _totalExtractMs / _generatedCount : 0.0;

    debugStats.value = SeekPreviewDebugStats(
      status: _statusText,
      quality: _currentQuality,
      level: _currentLevel,
      activeEngineLabel: _activeEngineLabel,
      avioExtractedFrames: _avioExtractedCount,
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
      spriteStatus: _spriteStatusText,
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

  int _timestampMsForIndex(int idx) {
    return (idx * _intervalSec * 1000).round();
  }

  int _twoKeyframeStepMs() {
    final byInterval = (_intervalSec * 1000 * 0.35).round();
    return max(2000, min(8000, byInterval));
  }

  bool _collidesWithNextSlot(int idx, int candidateMs) {
    if (_durationMs > 0 && candidateMs >= _durationMs) return true;
    final nextIdx = idx + 1;
    if (nextIdx < _totalFrames) {
      if (candidateMs >= _timestampMsForIndex(nextIdx)) return true;
      final nextKfMs = _slotKeyframePtsMs[nextIdx];
      if (nextKfMs != null && (candidateMs - nextKfMs).abs() < 1500) {
        return true;
      }
    }
    return false;
  }

  bool _collidesWithPrevSlot(int idx, int candidateMs) {
    if (candidateMs < 0) return true;
    final prevIdx = idx - 1;
    if (prevIdx >= 0) {
      final prevKfMs = _slotKeyframePtsMs[prevIdx];
      if (prevKfMs != null && (candidateMs - prevKfMs).abs() < 1500) {
        return true;
      }
    }
    return false;
  }

  /// 失败后安排重试并追加到任务队列末尾：
  /// - 第 1 次重试：原位重试（相同时间戳）。
  /// - 第 2 次起：每次往后移动 2 个关键帧步长；若与后面的关键帧/槽位重复或越界，则改为往前移动。
  /// - 最多重试 8 次。
  void _scheduleFrameRetry({
    required int idx,
    required int failedTsMs,
    required int workerId,
    required int elapsedMs,
    required String itemName,
  }) {
    final prevCount = _frameRetryCounts[idx] ?? 0;
    if (prevCount >= _maxFrameRetries) {
      _addDebugLog('W$workerId #$idx 失败，已达重试上限($_maxFrameRetries)');
      AppLogger.instance.log(
        'PREVIEW',
        '预览帧放弃重试($itemName #$idx @${failedTsMs}ms): 已重试 $_maxFrameRetries/$_maxFrameRetries 次, 耗时=${elapsedMs}ms',
      );
      return;
    }

    final nextRetry = prevCount + 1;
    _frameRetryCounts[idx] = nextRetry;
    final origMs = _timestampMsForIndex(idx);
    final stepMs = _twoKeyframeStepMs();
    int nextTsMs = origMs;
    String action;

    if (nextRetry == 1) {
      nextTsMs = origMs;
      action = '原位重试';
    } else {
      bool goBackward = _frameShiftBackward[idx] ?? false;
      if (!goBackward) {
        final fHop = (_frameForwardHops[idx] ?? 0) + 1;
        final cand = origMs + fHop * stepMs;
        if (_collidesWithNextSlot(idx, cand)) {
          goBackward = true;
          _frameShiftBackward[idx] = true;
        } else {
          _frameForwardHops[idx] = fHop;
          nextTsMs = cand;
          action = '后移+$fHop*2关键帧(+${fHop * stepMs}ms)';
        }
      }
      if (goBackward) {
        final bHop = (_frameBackwardHops[idx] ?? 0) + 1;
        _frameBackwardHops[idx] = bHop;
        int cand = max(0, origMs - bHop * stepMs);
        if (_collidesWithPrevSlot(idx, cand) && cand > 0) {
          cand = max(0, cand - stepMs ~/ 2);
        }
        nextTsMs = cand;
        action = '前移-$bHop*2关键帧(-${bHop * stepMs}ms)';
      } else {
        final fHop = _frameForwardHops[idx] ?? 0;
        action = '后移+$fHop*2关键帧(+${fHop * stepMs}ms)';
      }
    }

    _frameRetryTargetMs[idx] = nextTsMs;
    _pendingQueue.addLast(idx);
    _addDebugLog('W$workerId #$idx 失败 -> 排队重试($nextRetry/$_maxFrameRetries, $action)');
    AppLogger.instance.log(
      'PREVIEW',
      '预览帧失败加入末尾重试($itemName #$idx, $nextRetry/$_maxFrameRetries, $action): ${failedTsMs}ms -> ${nextTsMs}ms, 耗时=${elapsedMs}ms',
    );
  }

  int indexForPositionMs(int positionMs) {
    if (_totalFrames <= 1 || _durationMs <= 0 || _intervalSec <= 0) return 0;
    final sec = (positionMs.clamp(0, _durationMs)) / 1000.0;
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

  /// 按需通过正式 SMB AVIO 链路高速提取目标时间点关键帧。
  /// 命中后自动写入内存帧缓存，失败时返回 null 以便无缝回退。
  Future<Uint8List?> extractKeyframeOnDemand({
    required BrowserItem item,
    required int positionMs,
    int maxEdge = 240,
  }) async {
    final memHit = getFrameForPositionMs(positionMs);
    if (memHit != null) return memHit;
    if (!Smb2AvioService.instance.canHandleItem(item)) {
      return null;
    }
    final res = await Smb2AvioService.instance.extractKeyframe(
      item: item,
      targetMs: positionMs,
      maxEdge: maxEdge,
      quality: 76,
    );
    if (res == null || res.bytes.isEmpty) return null;
    final idx = indexForPositionMs(res.keyframePtsMs);
    final prev = _memFrames.putIfAbsent(idx, () => res.bytes);
    if (identical(prev, res.bytes)) {
      _memoryBytes += res.bytes.length;
      _dirtyForSpriteSheet = true;
    }
    _avioExtractedCount++;
    _lastFrameMs = res.elapsedMs;
    _activeEngineLabel = res.source == 'disk_l2'
        ? 'AVIO(L2)'
        : ('libsmb2+AVIO');
    _addDebugLog('实时 $_activeEngineLabel ${res.elapsedMs}ms (${res.bytes.length}B)');
    return res.bytes;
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
      await instance._diskWriteChain;
      final root = await _rootCacheDir();
      if (await root.exists()) {
        await root.delete(recursive: true);
      }
    } catch (e) {
      AppLogger.instance.log('SEEK_PREVIEW', '捕获异常(L499): $e');
    }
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

  int? _parseFrameIndexFromFilename(String filename) {
    final lower = filename.toLowerCase();
    if (!lower.endsWith('.jpg') || lower == _spriteFileName) return null;
    final stem = filename.substring(0, filename.length - 4);
    final sep = stem.indexOf('_');
    final idxPart = sep > 0 ? stem.substring(0, sep) : stem;
    return int.tryParse(idxPart);
  }


  Future<List<int>> _loadOrInitCache({
    required Directory videoDir,
    required BrowserItem item,
    required int durationMs,
    required SeekPreviewQuality quality,
    required int sid,
  }) async {
    // 若刚才退出的是同一个视频且异步落盘尚未完成，等待它写完避免读写竞态
    if (_lastPersistDirPath == videoDir.path) {
      await _diskWriteChain;
    }

    final modifiedMs = item.modified?.millisecondsSinceEpoch ?? 0;
    final manifestFile = File(p.join(videoDir.path, _manifestFileName));
    final spriteFile = File(p.join(videoDir.path, _spriteFileName));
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
        final currentEngine = item.sourceType == MediaSourceType.smb
            ? 'libsmb2-ffmpeg-avio-v1'
            : 'ffmpegkit-v1';
        // Older SMB preview manifests may contain frames made by the retired
        // Android retriever. Invalidate only those SMB caches; preserve the
        // unchanged local/WebDAV FFmpegKit caches.
        final savedEngine = jsonMap['engine'] as String? ??
            (item.sourceType == MediaSourceType.smb ? 'legacy-smb' : 'ffmpegkit-v1');

        if (savedMod == modifiedMs &&
            savedEngine == currentEngine &&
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
          _activeManifestMeta = jsonMap;

          // 优先读取 Sprite Sheet，若不存在则兼容读取历史零散 .jpg 并标记需要迁移
          final spriteMeta = jsonMap['sprite'] as Map<String, dynamic>?;
          bool loadedFromSprite = false;
          if (spriteMeta != null && await spriteFile.exists()) {
            try {
              final sheetBytes = await spriteFile.readAsBytes();
              final cols = (spriteMeta['cols'] as num?)?.toInt() ?? 0;
              final rows = (spriteMeta['rows'] as num?)?.toInt() ?? 0;
              final tileW = (spriteMeta['tileW'] as num?)?.toInt() ?? 0;
              final tileH = (spriteMeta['tileH'] as num?)?.toInt() ?? 0;
              final slots = (spriteMeta['slots'] as List<dynamic>?)
                      ?.map((e) => (e as num).toInt())
                      .toList() ??
                  const <int>[];
              if (sheetBytes.length > 300 && slots.isNotEmpty) {
                final decodedMap = await _runDecodeSpriteSheet({
                  'bytes': sheetBytes,
                  'cols': cols,
                  'rows': rows,
                  'tileW': tileW,
                  'tileH': tileH,
                  'slots': slots,
                  'totalFrames': _totalFrames,
                });
                if (sid != _sessionId || !_running) return const [];
                decodedMap.forEach((idx, bytes) {
                  _memFrames[idx] = bytes;
                  _memoryBytes += bytes.length;
                  _diskLoadedCount++;
                  _tryLockFixedScaleFromJpeg(bytes);
                });
                loadedFromSprite = true;
                _spriteStatusText = 'Sprite:命中($_diskLoadedCount/$_totalFrames)';
              }
            } catch (e) {
              AppLogger.instance.log(
                'PREVIEW',
                '读取 Sprite Sheet 失败，尝试回退读取零散帧(${item.name}): $e',
              );
            }
          }

          if (!loadedFromSprite) {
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
                    _tryLockFixedScaleFromJpeg(bytes);
                  }
                } catch (e) {
                  AppLogger.instance.log('SEEK_PREVIEW', '捕获异常(L806): $e');
                }
              }));
            }
            if (_memFrames.isNotEmpty) {
              _dirtyForSpriteSheet = true;
              _spriteStatusText = 'Sprite:待迁移($_diskLoadedCount)';
            }
          }

          final remaining =
              order.where((idx) => !_memFrames.containsKey(idx)).toList();
          AppLogger.instance.log(
            'PREVIEW',
            '命中磁盘缓存(${loadedFromSprite ? "SpriteSheet" : "旧版零散帧"}): ${item.name}, 已加载 ${_memFrames.length}/$_totalFrames 帧, 剩余待生成 ${remaining.length} 帧',
          );
          _addDebugLog('命中缓存(${loadedFromSprite ? "Sprite" : "旧版"}): $_diskLoadedCount/$_totalFrames, 续抽 ${remaining.length}');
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
      'engine': item.sourceType == MediaSourceType.smb
          ? 'libsmb2-ffmpeg-avio-v1'
          : 'ffmpegkit-v1',
      'modifiedMs': modifiedMs,
      'size': item.size,
      'quality': quality.name,
      'durationMs': _durationMs,
      'intervalSec': _intervalSec,
      'totalFrames': _totalFrames,
      'order': order,
      'complete': false,
      'lastAccessMs': nowMs,
    };
    _activeManifestMeta = manifest;
    _spriteStatusText = 'Sprite:待生成';
    await manifestFile.writeAsString(jsonEncode(manifest));
    _addDebugLog(
      '新建索引表: $_totalFrames 帧, 平均间隔 ${_intervalSec.toStringAsFixed(2)}s',
    );
    return order;
  }


  Future<void> stopAndClear() async {
    final prevSid = _sessionId;
    final wasRunning = _running;
    final activeSmbItem = _activeSmbItem;
    final activeWorkerCount = _activeSmbWorkerCount;
    _activeSmbItem = null;
    _activeSmbWorkerCount = 0;
    if (activeSmbItem != null) {
      // Cancel the base on-demand session and cancel+release all dedicated
      // background worker sessions (#pw0..#pwN) so SMB handles and caches are freed.
      unawaited(Smb2AvioService.instance.cancelSession(activeSmbItem));
      for (int w = 0; w < activeWorkerCount; w++) {
        final suffix = '#pw$w';
        unawaited(
          Smb2AvioService.instance.cancelSession(
            activeSmbItem,
            sessionSuffix: suffix,
          ),
        );
        unawaited(
          Smb2AvioService.instance.releaseSession(
            activeSmbItem,
            sessionSuffix: suffix,
          ),
        );
      }
    }

    // 退出视频时，若内存中有新增/未持久化帧，先拍摄快照再立即清空内存，异步不阻塞写入 Sprite Sheet
    if (_dirtyForSpriteSheet &&
        _memFrames.isNotEmpty &&
        _activeVideoDir != null &&
        _activeManifestMeta != null) {
      final dirSnapshot = _activeVideoDir!;
      final metaSnapshot = Map<String, dynamic>.from(_activeManifestMeta!);
      final framesSnapshot = Map<int, Uint8List>.from(_memFrames);
      final nameSnapshot = _activeItemName ?? p.basename(dirSnapshot.path);
      _dirtyForSpriteSheet = false;
      _scheduleSpriteSheetPersist(
        videoDir: dirSnapshot,
        manifestMeta: metaSnapshot,
        framesSnapshot: framesSnapshot,
        itemName: nameSnapshot,
        reason: 'exit',
      );
    }

    _sessionId++;
    _running = false;
    _pausedForBuffering = false;
    _pendingQueue.clear();
    _memFrames.clear();
    _slotKeyframePtsMs.clear();
    _frameRetryCounts.clear();
    _frameRetryTargetMs.clear();
    _frameForwardHops.clear();
    _frameBackwardHops.clear();
    _frameShiftBackward.clear();
    _activeVideoDir = null;
    _activeManifestMeta = null;
    _activeItemName = null;
    _dirtyForSpriteSheet = false;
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
      try {
        final tmp = await getTemporaryDirectory();
        for (int w = 0; w < 6; w++) {
          final f = File(p.join(tmp.path, '_pxr_seek_preview_w$w.jpg'));
          if (await f.exists()) {
            await f.delete().catchError((_) => f);
          }
        }
        final batchDir = Directory(p.join(tmp.path, '_pxr_stream_s$prevSid'));
        if (await batchDir.exists()) {
          await batchDir.delete(recursive: true).catchError((_) => batchDir);
        }
      } catch (e) {
        AppLogger.instance.log('SEEK_PREVIEW', '捕获异常(L1467): $e');
      }
      AppLogger.instance.log(
        'PREVIEW',
        '已停止后台预览抽帧并释放内存（Sprite Sheet 持久化已异步排队，不阻塞退出）',
      );
    }
  }
}
