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

  /// 从已生成 JPEG 字节的 SOF0..SOF3 头快速提取输出宽高，用于锁定后续帧的固定 scale 滤镜。
  void _tryLockFixedScaleFromJpeg(Uint8List b) {
    return;
    if (b[0] != 0xFF || b[1] != 0xD8) return;
    int i = 2;
    while (i + 9 < b.length) {
      if (b[i] != 0xFF) break;
      final marker = b[i + 1];
      if (marker == 0xD9 || marker == 0xDA) break;
      if (marker >= 0xC0 && marker <= 0xC3) {
        final h = (b[i + 5] << 8) | b[i + 6];
        final w = (b[i + 7] << 8) | b[i + 8];
        if (w > 0 && h > 0 && (w % 2 == 0) && (h % 2 == 0)) {
          // Fixed scale lock removed; always use dynamic scale expression.
        }
        return;
      }
      if (i + 3 >= b.length) break;
      final segLen = (b[i + 2] << 8) | b[i + 3];
      if (segLen < 2) break;
      i += 2 + segLen;
    }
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

  int? _parseFrameIndexFromFilename(String filename) {
    final lower = filename.toLowerCase();
    if (!lower.endsWith('.jpg') || lower == _spriteFileName) return null;
    final stem = filename.substring(0, filename.length - 4);
    final sep = stem.indexOf('_');
    final idxPart = sep > 0 ? stem.substring(0, sep) : stem;
    return int.tryParse(idxPart);
  }

  Future<void> _deleteLegacyLooseFrames(Directory videoDir) async {
    try {
      await for (final entity in videoDir.list(followLinks: false)) {
        if (entity is File) {
          final name = p.basename(entity.path);
          if (_parseFrameIndexFromFilename(name) != null) {
            await entity.delete().catchError((_) => entity);
          }
        }
      }
    } catch (e) {
      AppLogger.instance.log('SEEK_PREVIEW', '捕获异常(L585): $e');
    }
  }

  /// 异步非阻塞将当前内存帧打包为 Sprite Sheet JPEG 并原子替换旧文件。
  void _scheduleSpriteSheetPersist({
    required Directory videoDir,
    required Map<String, dynamic> manifestMeta,
    required Map<int, Uint8List> framesSnapshot,
    required String itemName,
    required String reason,
  }) {
    if (framesSnapshot.isEmpty) return;
    _lastPersistDirPath = videoDir.path;
    final copiedMeta = Map<String, dynamic>.from(manifestMeta);
    final isCurrentDir = _activeVideoDir?.path == videoDir.path;
    if (isCurrentDir) {
      _spriteStatusText = 'Sprite:保存中(${framesSnapshot.length})';
      _emitDebugStats();
    }

    _enqueueDiskWrite(() async {
      final sw = Stopwatch()..start();
      try {
        if (!await videoDir.exists()) {
          await videoDir.create(recursive: true);
        }
        final sortedKeys = framesSnapshot.keys.toList()..sort();
        final frameBytes = sortedKeys.map((k) => framesSnapshot[k]!).toList();
        final totalFrames = (copiedMeta['totalFrames'] as num?)?.toInt() ?? 0;

        final encoded = await _runEncodeSpriteSheet({
          'indices': sortedKeys,
          'frames': frameBytes,
          'quality': 82,
        });
        if (encoded == null) {
          AppLogger.instance.log(
            'PREVIEW',
            'Sprite Sheet 编码为空($itemName, reason=$reason)',
          );
          return;
        }

        final jpegBytes = encoded['jpeg'] as Uint8List;
        final slots = encoded['slots'] as List<int>;
        final spriteTmp = File(p.join(videoDir.path, '$_spriteFileName.tmp'));
        final spriteFinal = File(p.join(videoDir.path, _spriteFileName));
        final manifestTmp =
            File(p.join(videoDir.path, '$_manifestFileName.tmp'));
        final manifestFinal = File(p.join(videoDir.path, _manifestFileName));

        await spriteTmp.writeAsBytes(jpegBytes, flush: true);
        if (await spriteFinal.exists()) {
          await spriteFinal.delete().catchError((_) => spriteFinal);
        }
        await spriteTmp.rename(spriteFinal.path);

        copiedMeta['sprite'] = {
          'file': _spriteFileName,
          'cols': encoded['cols'],
          'rows': encoded['rows'],
          'tileW': encoded['tileW'],
          'tileH': encoded['tileH'],
          'slots': slots,
        };
        copiedMeta['complete'] = totalFrames > 0 && slots.length >= totalFrames;
        copiedMeta['lastAccessMs'] = DateTime.now().millisecondsSinceEpoch;

        await manifestTmp.writeAsString(jsonEncode(copiedMeta), flush: true);
        if (await manifestFinal.exists()) {
          await manifestFinal.delete().catchError((_) => manifestFinal);
        }
        await manifestTmp.rename(manifestFinal.path);

        await _deleteLegacyLooseFrames(videoDir);

        final mb = (jpegBytes.length / (1024 * 1024)).toStringAsFixed(2);
        AppLogger.instance.log(
          'PREVIEW',
          'Sprite Sheet 持久化完成($reason): $itemName, ${slots.length}/$totalFrames 帧, ${encoded['cols']}x${encoded['rows']}, ${mb}MB, 耗时=${sw.elapsedMilliseconds}ms',
        );
        if (_activeVideoDir?.path == videoDir.path) {
          _spriteStatusText = 'Sprite:已写盘(${slots.length}/$totalFrames)';
          _emitDebugStats();
        }
      } catch (e) {
        AppLogger.instance.log(
          'PREVIEW',
          'Sprite Sheet 持久化失败($reason, $itemName): $e',
        );
        if (_activeVideoDir?.path == videoDir.path) {
          _spriteStatusText = 'Sprite:写盘失败';
          _emitDebugStats();
        }
      } finally {
        if (_lastPersistDirPath == videoDir.path) {
          _lastPersistDirPath = null;
        }
      }
    });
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
          } catch (e) {
            AppLogger.instance.log('SEEK_PREVIEW', '捕获异常(L883): $e');
          }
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
    } catch (e) {
      AppLogger.instance.log('SEEK_PREVIEW', '捕获异常(L914): $e');
    }
  }

  Future<void> startForVideo({
    required BrowserItem item,
    required int durationMs,
    required SeekPreviewLevel level,
    SeekPreviewQuality quality = SeekPreviewQuality.performance,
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

    final isSmb = item.sourceType == MediaSourceType.smb;
    final useNativeAvio = Smb2AvioService.instance.canHandleItem(item);
    final avioEngineName = switch (item.sourceType) {
      MediaSourceType.smb => 'libsmb2+AVIO',
      MediaSourceType.local => 'Local+AVIO',
      MediaSourceType.webdav => 'WebDAV+AVIO',
    };
    _activeSmbItem = useNativeAvio ? item : null;
    final sid = ++_sessionId;
    _running = true;
    _avioExtractedCount = 0;
    _activeEngineLabel = useNativeAvio ? avioEngineName : 'FFmpeg';
    _statusText = '加载索引与缓存中';
    _addDebugLog('启动抽帧: ${useNativeAvio ? avioEngineName : "FFmpeg"}');
    AppLogger.instance.log(
      'PREVIEW',
      '启动参数: item=${item.name}, extraction=${useNativeAvio ? avioEngineName : "FFmpeg"}',
    );
    _emitDebugStats();

    // SMB bypasses the HTTP proxy; local/WebDAV keep src for optional FFmpegKit fallback.
    final String src = isSmb
        ? ''
        : (item.sourceType == MediaSourceType.local
            ? item.path
            : SmbStreamProxy.instance.buildUrl(
                serverId: item.requireServerId(),
                smbPath: item.path,
                size: item.size,
                isPreview: true,
                isWebDav: true,
              ));

    final rootDir = await _rootCacheDir();
    final dirName = CacheKeyUtils.safeFileStem(item.cacheKey);
    final videoDir = Directory(p.join(rootDir.path, dirName));
    _activeVideoDir = videoDir;
    _activeItemName = item.name;
    _dirtyForSpriteSheet = false;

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
      if (_dirtyForSpriteSheet && _activeManifestMeta != null) {
        _dirtyForSpriteSheet = false;
        _scheduleSpriteSheetPersist(
          videoDir: videoDir,
          manifestMeta: _activeManifestMeta!,
          framesSnapshot: Map<int, Uint8List>.from(_memFrames),
          itemName: item.name,
          reason: 'migrate_complete',
        );
      }
      return;
    }

    // Keep the worker count that was measured in the original 17 FPS build.
    // The native AVIO session serializes access to its reusable demuxer and
    // decoder; keeping the established queue depth avoids changing the
    // scheduler while we remove the Phase-2 I/O contention and seek overhead.
    final (workers, delayMs, startupDelayMs) = _levelParams(level);
    // Each native AVIO background preview worker uses its own independent
    // session key (#pw<id>) so multiple workers extract in true parallel.
    _activeSmbWorkerCount = useNativeAvio ? workers : 0;
    _statusText = '等待延迟启动(${startupDelayMs}ms)';
    _addDebugLog('延迟 ${startupDelayMs}ms 后启动 $workers 路');
    AppLogger.instance.log(
      'PREVIEW',
      '启动拖动预览(${useNativeAvio ? avioEngineName : "FFmpeg"}/${quality.name}/${level.name}, $workers路, 索引=固定间隔): ${item.name}, 总帧数=$_totalFrames, 待生成=${remainingOrder.length}',
    );

    await Future.delayed(Duration(milliseconds: startupDelayMs));
    if (sid != _sessionId || !_running) return;

    _extractStartMs = DateTime.now().millisecondsSinceEpoch;
    _statusText = _pausedForBuffering ? '缓冲让路暂停中' : '后台抽帧中';

    final tmp = await getTemporaryDirectory();
    // Native AVIO handles SMB, Local, and WebDAV directly with parallel workers;
    // keep FFmpeg streaming-batch mode only when native AVIO is unavailable.
    final isHybrid = !useNativeAvio && remainingOrder.length > 24;

    if (isHybrid) {
      final stage1 = remainingOrder.take(24).toList();
      final stage2Raw = remainingOrder.skip(24).toList();
      _pendingQueue
        ..clear()
        ..addAll(stage1);
      _statusText = '阶段1: 锚点抽帧(${stage1.length})';
      _emitDebugStats();

      await Future.wait(
        List.generate(
          workers,
          (wId) => _runWorker(
            sid: sid,
            workerId: wId,
            src: src,
            tmpDirPath: tmp.path,
            delayMs: delayMs,
            itemName: item.name,
            item: item,
          ),
        ),
      );
      if (sid != _sessionId || !_running) return;

      final stage2Remaining = stage2Raw
          .where((idx) => !_memFrames.containsKey(idx))
          .toList()
        ..sort();
      if (stage2Remaining.isNotEmpty) {
        _statusText = '阶段2: FFmpeg 连续批抽';
        _addDebugLog('进入 FFmpeg 流式批抽 (${stage2Remaining.length} 帧)');
        await _runFfmpegStreamStage2(
          sid: sid,
          src: src,
          tmpDirPath: tmp.path,
          targetIndices: stage2Remaining,
        );
        final missed = stage2Remaining
            .where((idx) => !_memFrames.containsKey(idx))
            .toList();
        if (missed.isNotEmpty && sid == _sessionId && _running) {
          _pendingQueue
            ..clear()
            ..addAll(missed);
          await Future.wait(
            List.generate(
              workers,
              (wId) => _runWorker(
                sid: sid,
                workerId: wId,
                src: src,
                tmpDirPath: tmp.path,
                delayMs: delayMs,
                itemName: item.name,
                item: item,
              ),
            ),
          );
        }
      }
    } else {
      _pendingQueue
        ..clear()
        ..addAll(remainingOrder);
      _emitDebugStats();
      await Future.wait(
        List.generate(
          workers,
          (wId) => _runWorker(
            sid: sid,
            workerId: wId,
            src: src,
            tmpDirPath: tmp.path,
            delayMs: delayMs,
            itemName: item.name,
            item: item,
          ),
        ),
      );
    }

    if (sid == _sessionId) {
      _running = false;
      _statusText = '全部生成完成';
      _addDebugLog('抽帧完成: ${_memFrames.length}/$_totalFrames 帧，异步合并 Sprite Sheet');
      if (_dirtyForSpriteSheet &&
          _memFrames.isNotEmpty &&
          _activeVideoDir != null &&
          _activeManifestMeta != null) {
        _dirtyForSpriteSheet = false;
        _scheduleSpriteSheetPersist(
          videoDir: _activeVideoDir!,
          manifestMeta: _activeManifestMeta!,
          framesSnapshot: Map<int, Uint8List>.from(_memFrames),
          itemName: item.name,
          reason: 'complete',
        );
      }
      unawaited(_enforceDiskQuota(maxCacheMb, activeDirName: dirName));
      AppLogger.instance.log(
        'PREVIEW',
        '预览抽帧结束: ${item.name}, 已缓存 ${_memFrames.length}/$_totalFrames 帧',
      );
    }
  }

  /// 阶段 2（FFmpeg 混合流式批抽）：
  /// 按连续时间段单次拉流输出 fps=1/interval 序列帧，同时边生成边读入内存（完成后统一打包 Sprite Sheet）。
  Future<void> _runFfmpegStreamStage2({
    required int sid,
    required String src,
    required String tmpDirPath,
    required List<int> targetIndices,
  }) async {
    if (targetIndices.isEmpty || _intervalSec <= 0) return;
    final batchDir = Directory(p.join(tmpDirPath, '_pxr_stream_s$sid'));
    if (await batchDir.exists()) {
      await batchDir.delete(recursive: true).catchError((_) => batchDir);
    }
    await batchDir.create(recursive: true);

    final startIdx = targetIndices.first;
    final endIdx = targetIndices.last;
    final startSec = startIdx * _intervalSec;
    final durSec = max(1.0, (endIdx - startIdx + 1) * _intervalSec);
    final fpsExpr = '1/${_intervalSec.toStringAsFixed(4)}';
    final scalePart =
        "scale='if(gte(iw,ih),240,-2)':'if(gte(iw,ih),-2,240)':flags=fast_bilinear,format=yuv420p";
    final outPattern = p.join(batchDir.path, 'f_%05d.jpg');

    final args = <String>[
      '-hide_banner',
      '-loglevel', 'error',
      '-fflags', '+nobuffer+discardcorrupt',
      '-flags2', 'fast',
      '-threads', '2',
      '-skip_loop_filter', 'all',
      '-skip_frame', 'nokey',
      '-noaccurate_seek',
      if (startSec > 0.2) ...['-ss', startSec.toStringAsFixed(2)],
      '-t', durSec.toStringAsFixed(2),
      '-i', src,
      '-an', '-sn', '-dn',
      '-vf', 'fps=$fpsExpr,$scalePart',
      '-strict', 'unofficial',
      '-q:v', '8',
      '-y',
      outPattern,
    ];

    final targetSet = targetIndices.toSet();
    final consumed = <int>{};
    bool ffmpegDone = false;
    final sw = Stopwatch()..start();

    Future<void> scanProduced({bool flushLast = false}) async {
      if (!await batchDir.exists()) return;
      final files = await batchDir
          .list(followLinks: false)
          .where((e) => e is File && e.path.endsWith('.jpg'))
          .cast<File>()
          .toList();
      files.sort((a, b) => a.path.compareTo(b.path));
      final limit = flushLast ? files.length : max(0, files.length - 1);
      for (int i = 0; i < limit; i++) {
        final f = files[i];
        final name = p.basenameWithoutExtension(f.path);
        final seq = int.tryParse(name.replaceFirst('f_', ''));
        if (seq == null || consumed.contains(seq)) continue;
        final mappedIdx = startIdx + seq - 1;
        consumed.add(seq);
        if (!targetSet.contains(mappedIdx) || _memFrames.containsKey(mappedIdx)) {
          await f.delete().catchError((_) => f);
          continue;
        }
        try {
          final b = await f.readAsBytes();
          if (b.length > 300 && sid == _sessionId && _running) {
            _memFrames[mappedIdx] = b;
            _memoryBytes += b.length;
            _generatedCount++;
            _dirtyForSpriteSheet = true;
            _lastFrameMs = max(1, sw.elapsedMilliseconds ~/ max(1, _generatedCount));
            _totalExtractMs += _lastFrameMs;
            _tryLockFixedScaleFromJpeg(b);
          }
        } catch (e) {
          AppLogger.instance.log('SEEK_PREVIEW', '捕获异常(L1214): $e');
        }
        await f.delete().catchError((_) => f);
      }
      _emitDebugStats();
    }

    final poller = Timer.periodic(const Duration(milliseconds: 450), (_) {
      if (!ffmpegDone && sid == _sessionId && _running) {
        unawaited(scanProduced());
      }
    });

    try {
      await FFmpegKit.executeWithArguments(args);
    } finally {
      ffmpegDone = true;
      poller.cancel();
      if (sid == _sessionId && _running) {
        await scanProduced(flushLast: true);
      }
      if (await batchDir.exists()) {
        await batchDir.delete(recursive: true).catchError((_) => batchDir);
      }
    }
  }

  Future<void> _runWorker({
    required int sid,
    required int workerId,
    required String src,
    required String tmpDirPath,
    required int delayMs,
    required String itemName,
    BrowserItem? item,
  }) async {
    final outPath = p.join(tmpDirPath, '_pxr_seek_preview_w$workerId.jpg');
    final outFile = File(outPath);
    try {
      while (sid == _sessionId && _running && _pendingQueue.isNotEmpty) {
        while (_pausedForBuffering && sid == _sessionId && _running) {
          await Future.delayed(const Duration(milliseconds: 200));
        }
        if (sid != _sessionId || !_running || _pendingQueue.isEmpty) break;

        final idx = _pendingQueue.removeFirst();
        if (_memFrames.containsKey(idx)) continue;
        final tsMs = _frameRetryTargetMs[idx] ?? _timestampMsForIndex(idx);
        final sec = tsMs / 1000.0;
        final sw = Stopwatch()..start();
        Uint8List? bytes;
        int? decodedKeyframePtsMs;

        final isSmb = item?.sourceType == MediaSourceType.smb;
        final useAvio = item != null && Smb2AvioService.instance.canHandleItem(item);
        if (useAvio) {
          final avioRes = await Smb2AvioService.instance.extractKeyframe(
            item: item,
            targetMs: tsMs,
            maxEdge: 240,
            quality: 75,
            useBucket: false,
            latestWins: false,
            sessionSuffix: '#pw$workerId',
          );
          if (avioRes != null && avioRes.bytes.length > 300) {
            bytes = avioRes.bytes;
            decodedKeyframePtsMs = avioRes.keyframePtsMs;
            _avioExtractedCount++;
            _activeEngineLabel = avioRes.source == 'disk_l2'
                ? 'AVIO disk cache'
                : switch (item.sourceType) {
                    MediaSourceType.smb => 'libsmb2+AVIO',
                    MediaSourceType.local => 'Local+AVIO',
                    MediaSourceType.webdav => 'WebDAV+AVIO',
                  };
          }
        }
        if (bytes == null && !isSmb && src.isNotEmpty && sid == _sessionId && _running) {
          if (await outFile.exists()) {
            await outFile.delete().catchError((_) => outFile);
          }
          final vf =
              "scale='if(gte(iw,ih),240,-2)':'if(gte(iw,ih),-2,240)':flags=fast_bilinear,format=yuv420p";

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
            '-vf', vf,
            '-strict', 'unofficial',
            '-q:v', '8',
            '-y',
            outPath,
          ];

          final session = await FFmpegKit.executeWithArguments(args);
          if (sid != _sessionId || !_running) break;
          final rc = await session.getReturnCode();
          if (ReturnCode.isSuccess(rc) && await outFile.exists()) {
            final readBytes = await outFile.readAsBytes();
            if (readBytes.length > 300) {
              bytes = readBytes;
              _tryLockFixedScaleFromJpeg(readBytes);
            }
          }
        }

        sw.stop();
        if (sid != _sessionId || !_running) break;

        if (bytes != null) {
          _memFrames[idx] = bytes;
          _slotKeyframePtsMs[idx] = decodedKeyframePtsMs ?? tsMs;
          _frameRetryCounts.remove(idx);
          _frameRetryTargetMs.remove(idx);
          _frameForwardHops.remove(idx);
          _frameBackwardHops.remove(idx);
          _frameShiftBackward.remove(idx);
          _memoryBytes += bytes.length;
          _generatedCount++;
          _dirtyForSpriteSheet = true;
          _lastFrameMs = sw.elapsedMilliseconds;
          _totalExtractMs += _lastFrameMs;
          final kb = (bytes.length / 1024).toStringAsFixed(1);
          final tag = item?.sourceType == MediaSourceType.smb ? 'A' : 'F';
          _addDebugLog(
            '$tag$workerId #$idx (${sec.toStringAsFixed(1)}s) ${_lastFrameMs}ms ${kb}KB',
          );
        } else {
          _scheduleFrameRetry(
            idx: idx,
            failedTsMs: tsMs,
            workerId: workerId,
            elapsedMs: sw.elapsedMilliseconds,
            itemName: itemName,
          );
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
