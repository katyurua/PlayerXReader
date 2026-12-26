import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:ffmpeg_kit_flutter_new/ffmpeg_kit.dart';
import 'package:ffmpeg_kit_flutter_new/ffprobe_kit.dart';
import 'package:ffmpeg_kit_flutter_new/return_code.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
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
  final SeekPreviewEngine engine;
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
  final bool usingKeyframeIndex;
  final String keyframeIndexSource;
  final String spriteStatus;
  final List<String> logs;

  const SeekPreviewDebugStats({
    this.status = '空闲',
    this.quality = SeekPreviewQuality.performance,
    this.level = SeekPreviewLevel.aggressive,
    this.engine = SeekPreviewEngine.ffmpeg,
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
    this.usingKeyframeIndex = false,
    this.keyframeIndexSource = '固定间隔',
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
/// 支持四种抽帧引擎：
/// - `ffmpeg`（默认）：目前稳定工作的 FFmpeg 抽帧流程，可选首帧后锁定固定缩放尺寸。
/// - `nativeRetriever`：Android 原生 `MediaMetadataRetriever` 硬解最近关键帧并内存直出 JPEG，不兼容时自动回退 FFmpeg。
/// - `ffmpegHybrid`：FFmpeg 兼容 + 两阶段混合模式（阶段1抽24个全片锚点，阶段2流式批抽）。
/// - `nativeHybrid`：Android 原生硬解 + 两阶段混合模式（阶段1抽24个全片锚点，阶段2时间轴顺序推进硬解）。
/// 可选实验功能：通过 FFprobe 读取视频自身关键帧索引抽帧，失败或不支持时自动回退固定间隔。
class SeekPreviewService {
  SeekPreviewService._();

  static final SeekPreviewService instance = SeekPreviewService._();

  static const MethodChannel _nativeChannel =
      MethodChannel('com.katyurua.playerxreader/seek_preview');
  static const String _cacheFolderName = 'seek_preview_cache';
  static const String _manifestFileName = 'manifest.json';
  static const String _spriteFileName = 'sprite.jpg';

  final ValueNotifier<SeekPreviewDebugStats> debugStats = ValueNotifier(
    const SeekPreviewDebugStats(),
  );

  int _sessionId = 0;
  bool _running = false;
  bool _pausedForBuffering = false;

  double _intervalSec = 1.0;
  int _totalFrames = 0;
  int _durationMs = 0;
  SeekPreviewQuality _currentQuality = SeekPreviewQuality.performance;
  SeekPreviewLevel _currentLevel = SeekPreviewLevel.aggressive;
  SeekPreviewEngine _currentEngine = SeekPreviewEngine.ffmpeg;
  bool _useFixedScale = true;
  bool _usingKeyframeIndex = false;
  String _keyframeIndexSource = '固定间隔';
  List<int> _keyframeTimestampsMs = const [];
  int? _activeProbeSessionId;
  String? _fixedScaleFilter;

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

  final Map<int, Uint8List> _memFrames = {};
  final Queue<int> _pendingQueue = Queue<int>();
  Future<void> _diskWriteChain = Future.value();

  int get totalFrames => _totalFrames;
  double get intervalSec => _intervalSec;
  int get cachedCount => _memFrames.length;
  bool get usingKeyframeIndex => _usingKeyframeIndex;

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
      engine: _currentEngine,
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
      usingKeyframeIndex: _usingKeyframeIndex,
      keyframeIndexSource: _keyframeIndexSource,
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
    if (_usingKeyframeIndex &&
        idx >= 0 &&
        idx < _keyframeTimestampsMs.length) {
      return _keyframeTimestampsMs[idx];
    }
    return (idx * _intervalSec * 1000).round();
  }

  int indexForPositionMs(int positionMs) {
    if (_totalFrames <= 1 || _durationMs <= 0) return 0;
    final clampedMs = positionMs.clamp(0, _durationMs);
    if (_usingKeyframeIndex && _keyframeTimestampsMs.isNotEmpty) {
      final list = _keyframeTimestampsMs;
      int lo = 0;
      int hi = list.length - 1;
      while (lo < hi) {
        final mid = (lo + hi) >> 1;
        if (list[mid] < clampedMs) {
          lo = mid + 1;
        } else {
          hi = mid;
        }
      }
      if (lo > 0 &&
          (clampedMs - list[lo - 1]).abs() <= (list[lo] - clampedMs).abs()) {
        return lo - 1;
      }
      return lo;
    }
    if (_intervalSec <= 0) return 0;
    final sec = clampedMs / 1000.0;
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

  /// 实验性：按需通过 libsmb2 (NDK) + FFmpeg 自定义 AVIO 高速提取目标时间点关键帧。
  /// 命中后自动写入内存帧缓存，失败或未启用时返回 null 以便无缝回退。
  Future<Uint8List?> extractKeyframeOnDemand({
    required BrowserItem item,
    required int positionMs,
    int maxEdge = 240,
  }) async {
    final memHit = getFrameForPositionMs(positionMs);
    if (memHit != null) return memHit;
    if (!Smb2AvioService.instance.isEnabled ||
        item.sourceType != MediaSourceType.smb) {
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
        : (res.source == 'trickplay' ? 'Trickplay' : 'libsmb2+AVIO');
    _addDebugLog('实时 $_activeEngineLabel ${res.elapsedMs}ms (${res.bytes.length}B)');
    return res.bytes;
  }

  /// 从已生成 JPEG 字节的 SOF0..SOF3 头快速提取输出宽高，用于锁定后续帧的固定 scale 滤镜。
  void _tryLockFixedScaleFromJpeg(Uint8List b) {
    if (!_useFixedScale || _fixedScaleFilter != null || b.length < 24) return;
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
          _fixedScaleFilter = 'scale=$w:$h:flags=fast_bilinear,format=yuv420p';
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
    _usingKeyframeIndex = false;
    _keyframeIndexSource = '固定间隔';
    _keyframeTimestampsMs = const [];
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

  /// 实验性：使用 FFprobe 解析视频自身的关键帧时间戳索引（单位 ms）。
  /// 使用 packet 级扫描（不解码视频帧）并带硬超时取消；超时、失败或关键帧不足时立即回退固定间隔。
  Future<List<int>?> _probeKeyframeTimestampsMs({
    required String src,
    required bool isLocal,
    required int durationMs,
    required int maxFrames,
    required String itemName,
    required int sid,
  }) async {
    final sw = Stopwatch()..start();
    final timeoutSec = isLocal ? 12 : 8;
    final completer = Completer<List<int>?>();
    int? probeSessionId;
    Timer? timer;

    void finish(List<int>? value) {
      timer?.cancel();
      if (!completer.isCompleted) {
        completer.complete(value);
      }
    }

    try {
      AppLogger.instance.log(
        'PREVIEW',
        'FFprobe 关键帧索引解析开始: $itemName (packet级, timeout=${timeoutSec}s, maxFrames=$maxFrames)',
      );
      final args = <String>[
        '-v', 'error',
        '-select_streams', 'v:0',
        '-show_entries', 'packet=pts_time,flags',
        '-of', 'csv=p=0',
        src,
      ];

      timer = Timer(Duration(seconds: timeoutSec), () {
        final pid = probeSessionId;
        AppLogger.instance.log(
          'PREVIEW',
          'FFprobe 关键帧索引超时(${timeoutSec}s, $itemName, session=$pid)，取消并回退至固定间隔',
        );
        if (pid != null) {
          unawaited(FFmpegKit.cancel(pid).catchError((_) {}));
        }
        finish(null);
      });

      final session = await FFprobeKit.executeWithArgumentsAsync(
        args,
        (completedSession) async {
          if (completer.isCompleted) return;
          if (sid != _sessionId || !_running) {
            finish(null);
            return;
          }
          try {
            final rc = await completedSession.getReturnCode();
            final out = await completedSession.getOutput() ?? '';
            if (!ReturnCode.isSuccess(rc)) {
              final logs = await completedSession.getAllLogsAsString() ?? '';
              AppLogger.instance.log(
                'PREVIEW',
                'FFprobe 关键帧索引失败($itemName, rc=$rc, ${sw.elapsedMilliseconds}ms): ${logs.trim()}，回退至固定间隔',
              );
              finish(null);
              return;
            }

            final rawMs = <int>[];
            final maxAllowedMs = durationMs + 2000;
            for (final rawLine in const LineSplitter().convert(out)) {
              final line = rawLine.trim();
              if (line.isEmpty) continue;
              final parts = line.split(',');
              if (parts.isEmpty) continue;
              final flags = parts.length >= 2 ? parts[1] : '';
              if (!flags.contains('K')) continue;
              final ptsStr = parts[0].trim();
              if (ptsStr.isEmpty || ptsStr == 'N/A') continue;
              final sec = double.tryParse(ptsStr);
              if (sec == null || !sec.isFinite || sec < 0) continue;
              final ms = (sec * 1000).round();
              if (ms <= maxAllowedMs) {
                rawMs.add(ms);
              }
            }
            if (rawMs.length < 2) {
              AppLogger.instance.log(
                'PREVIEW',
                'FFprobe 关键帧数量不足(${rawMs.length}, $itemName, ${sw.elapsedMilliseconds}ms)，回退至固定间隔',
              );
              finish(null);
              return;
            }

            rawMs.sort();
            final dedup = <int>[];
            for (final ms in rawMs) {
              if (dedup.isEmpty || ms - dedup.last >= 200) {
                dedup.add(ms);
              }
            }
            if (dedup.length < 2) {
              AppLogger.instance.log(
                'PREVIEW',
                'FFprobe 去重后关键帧不足(${dedup.length}, $itemName)，回退至固定间隔',
              );
              finish(null);
              return;
            }

            List<int> sampled;
            if (dedup.length <= maxFrames) {
              sampled = dedup;
            } else {
              sampled = List<int>.generate(maxFrames, (i) {
                final pos = (i * (dedup.length - 1) / (maxFrames - 1)).round();
                return dedup[pos];
              });
            }

            AppLogger.instance.log(
              'PREVIEW',
              'FFprobe 关键帧索引成功: $itemName, 原始=${dedup.length}, 采样=${sampled.length}, 耗时=${sw.elapsedMilliseconds}ms',
            );
            finish(sampled);
          } catch (e) {
            AppLogger.instance.log(
              'PREVIEW',
              'FFprobe 回调解析异常($itemName, ${sw.elapsedMilliseconds}ms): $e，回退至固定间隔',
            );
            finish(null);
          }
        },
      );
      probeSessionId = session.getSessionId();
      _activeProbeSessionId = probeSessionId;
      if (completer.isCompleted && probeSessionId != null) {
        unawaited(FFmpegKit.cancel(probeSessionId).catchError((_) {}));
        _activeProbeSessionId = null;
      }
      return await completer.future;
    } catch (e) {
      AppLogger.instance.log(
        'PREVIEW',
        'FFprobe 关键帧索引异常($itemName, ${sw.elapsedMilliseconds}ms): $e，回退至固定间隔',
      );
      finish(null);
      return null;
    } finally {
      timer?.cancel();
      if (_activeProbeSessionId == probeSessionId) {
        _activeProbeSessionId = null;
      }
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
      case SeekPreviewLevel.test4:
        return (4, 0, 500);
      case SeekPreviewLevel.test5:
        return (5, 0, 400);
      case SeekPreviewLevel.test6:
        return (6, 0, 300);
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
    } catch (_) {}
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
    required bool useKeyframeIndex,
    required String src,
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
        final savedKfMode = jsonMap['keyframeMode'] as bool? ?? false;
        final rawOrder = jsonMap['order'] as List<dynamic>?;
        final rawKfList = jsonMap['keyframeTimestampsMs'] as List<dynamic>?;

        final kfMatches = !useKeyframeIndex
            ? !savedKfMode
            : (savedKfMode && rawKfList != null && rawKfList.length == savedTotal);

        if (savedMod == modifiedMs &&
            savedSize == item.size &&
            savedQuality == quality.name &&
            kfMatches &&
            savedTotal > 0 &&
            savedInterval > 0 &&
            rawOrder != null &&
            rawOrder.length == savedTotal) {
          final order = rawOrder.map((e) => (e as num).toInt()).toList();
          _durationMs = savedDur > 0 ? savedDur : durationMs;
          _totalFrames = savedTotal;
          _intervalSec = savedInterval;
          _usingKeyframeIndex = savedKfMode;
          _keyframeIndexSource = savedKfMode
              ? ((jsonMap['keyframeSource'] as String?) == 'avio_index' ? 'AVIO容器索引' : 'FFprobe')
              : '固定间隔';
          _keyframeTimestampsMs = savedKfMode && rawKfList != null
              ? rawKfList.map((e) => (e as num).toInt()).toList()
              : const [];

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
                } catch (_) {}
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
            '命中磁盘缓存(${loadedFromSprite ? "SpriteSheet" : "旧版零散帧"}): ${item.name}, 模式=${_usingKeyframeIndex ? "FFprobe关键帧" : "固定间隔"}, 已加载 ${_memFrames.length}/$_totalFrames 帧, 剩余待生成 ${remaining.length} 帧',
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

    String keyframeSourceTag = 'fixed';
    if (useKeyframeIndex) {
      final (_, maxFrames) = _qualityParams(quality);
      List<int>? probed;

      // 优先：启用 libsmb2 + FFmpeg 9.1 AVIO 的 SMB 视频直接读取容器索引表 (MKV Cues / MP4 stss)，零全片扫描
      if (item.sourceType == MediaSourceType.smb &&
          Smb2AvioService.instance.isEnabled &&
          Platform.isAndroid) {
        _statusText = '读取 AVIO 容器关键帧索引中';
        _addDebugLog('优先从 libsmb2+FFmpeg 容器索引表读取关键帧...');
        probed = await Smb2AvioService.instance.getKeyframeIndex(
          item: item,
          maxFrames: maxFrames,
        );
        if (sid != _sessionId || !_running) return const [];
        if (probed != null && probed.length >= 2) {
          keyframeSourceTag = 'avio_index';
          _keyframeIndexSource = 'AVIO容器索引';
          _addDebugLog('AVIO 容器关键帧索引就绪: ${probed.length} 帧');
        } else {
          _addDebugLog('AVIO 容器索引未命中，回退 FFprobe...');
        }
      }

      // 回退：本地视频、未启用 AVIO 或容器无索引时尝试 FFprobe（带硬超时）
      if (probed == null || probed.length < 2) {
        _statusText = 'FFprobe 解析关键帧索引中';
        _addDebugLog('调用 FFprobe 解析视频关键帧索引...');
        probed = await _probeKeyframeTimestampsMs(
          src: src,
          isLocal: item.sourceType == MediaSourceType.local,
          durationMs: durationMs,
          maxFrames: maxFrames,
          itemName: item.name,
          sid: sid,
        );
        if (sid != _sessionId || !_running) return const [];
        if (probed != null && probed.length >= 2) {
          keyframeSourceTag = 'ffprobe';
          _keyframeIndexSource = 'FFprobe';
          _addDebugLog('FFprobe 关键帧索引就绪: ${probed.length} 帧');
        }
      }

      if (probed != null && probed.length >= 2) {
        _durationMs = durationMs;
        _usingKeyframeIndex = true;
        _keyframeTimestampsMs = probed;
        _totalFrames = probed.length;
        _intervalSec = (durationMs / 1000.0) / max(1, probed.length);
      } else {
        _configureSchedule(durationMs, quality);
        _addDebugLog('关键帧索引不可用/超时，回退固定间隔: $_totalFrames 帧');
      }
    } else {
      _configureSchedule(durationMs, quality);
    }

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
      'keyframeMode': _usingKeyframeIndex,
      'keyframeSource': keyframeSourceTag,
      if (_usingKeyframeIndex) 'keyframeTimestampsMs': _keyframeTimestampsMs,
      'complete': false,
      'lastAccessMs': nowMs,
    };
    _activeManifestMeta = manifest;
    _spriteStatusText = 'Sprite:待生成';
    await manifestFile.writeAsString(jsonEncode(manifest));
    _addDebugLog(
      '新建索引表(${_usingKeyframeIndex ? "关键帧" : "固定间隔"}): $_totalFrames 帧, 平均间隔 ${_intervalSec.toStringAsFixed(2)}s',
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
    SeekPreviewQuality quality = SeekPreviewQuality.performance,
    SeekPreviewEngine engine = SeekPreviewEngine.ffmpeg,
    bool fixedScale = true,
    int maxCacheMb = 1024,
    bool useKeyframeIndex = false,
  }) async {
    await stopAndClear();
    _currentLevel = level;
    _currentQuality = quality;
    _currentEngine = engine;
    _useFixedScale = fixedScale;
    _usingKeyframeIndex = false;
    _keyframeTimestampsMs = const [];
    if (!item.isVideo || level == SeekPreviewLevel.off || durationMs <= 2000) {
      _statusText = level == SeekPreviewLevel.off ? '已关闭' : '无需预览';
      _emitDebugStats();
      return;
    }

    final sid = ++_sessionId;
    _running = true;
    _avioExtractedCount = 0;
    _activeEngineLabel = Smb2AvioService.instance.isEnabled && item.sourceType == MediaSourceType.smb
        ? 'libsmb2+AVIO'
        : engine.name;
    _statusText = '加载索引与缓存中';
    _addDebugLog('启动参数: useKeyframeIndex=$useKeyframeIndex, avio=${Smb2AvioService.instance.isEnabled}, engine=${engine.name}');
    AppLogger.instance.log(
      'PREVIEW',
      '启动参数: item=${item.name}, useKeyframeIndex=$useKeyframeIndex, avioEnabled=${Smb2AvioService.instance.isEnabled}, engine=${engine.name}',
    );
    _emitDebugStats();

    final isLocal = item.sourceType == MediaSourceType.local;
    final String src = isLocal
        ? item.path
        : SmbStreamProxy.instance.buildUrl(
            serverId: item.smbServerId!,
            smbPath: item.path,
            size: item.size,
            isPreview: true,
            isWebDav: item.sourceType == MediaSourceType.webdav,
          );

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
      useKeyframeIndex: useKeyframeIndex,
      src: src,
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

    final (workers, delayMs, startupDelayMs) = _levelParams(level);
    _statusText = '等待延迟启动(${startupDelayMs}ms)';
    _addDebugLog('延迟 ${startupDelayMs}ms 后启动 $workers 路 (${engine.name})');
    AppLogger.instance.log(
      'PREVIEW',
      '启动拖动预览(${engine.name}/${quality.name}/${level.name}, $workers路, 索引=${_usingKeyframeIndex ? "FFprobe关键帧" : "固定间隔"}): ${item.name}, 总帧数=$_totalFrames, 待生成=${remainingOrder.length}',
    );

    await Future.delayed(Duration(milliseconds: startupDelayMs));
    if (sid != _sessionId || !_running) return;

    _extractStartMs = DateTime.now().millisecondsSinceEpoch;
    _statusText = _pausedForBuffering ? '缓冲让路暂停中' : '后台抽帧中';

    final tmp = await getTemporaryDirectory();
    final useNative =
        (engine == SeekPreviewEngine.nativeRetriever ||
            engine == SeekPreviewEngine.nativeHybrid) &&
        Platform.isAndroid;
    final isHybrid = (engine == SeekPreviewEngine.ffmpegHybrid ||
            engine == SeekPreviewEngine.nativeHybrid) &&
        !_usingKeyframeIndex;

    if (isHybrid && remainingOrder.length > 24) {
      // 阶段 1：先按分层步长抽取前 24 个全片骨架锚点
      final stage1 = remainingOrder.take(24).toList();
      final stage2Raw = remainingOrder.skip(24).toList();
      _pendingQueue
        ..clear()
        ..addAll(stage1);
      _statusText = '阶段1: 骨架锚点(${stage1.length})';
      _emitDebugStats();

      await Future.wait(
        List.generate(
          workers,
          (wId) => _runWorker(
            sid: sid,
            workerId: wId,
            src: src,
            isLocal: isLocal,
            useNative: useNative,
            tmpDirPath: tmp.path,
            delayMs: delayMs,
            itemName: item.name,
            item: item,
          ),
        ),
      );
      if (sid != _sessionId || !_running) return;

      // 阶段 2：按模式执行顺序批抽 / 时间轴顺序推进
      final stage2Remaining =
          stage2Raw.where((idx) => !_memFrames.containsKey(idx)).toList()
            ..sort();
      if (stage2Remaining.isNotEmpty) {
        if (engine == SeekPreviewEngine.ffmpegHybrid) {
          _statusText = '阶段2: FFmpeg流式批抽';
          _addDebugLog('进入阶段2 FFmpeg流式批抽 (${stage2Remaining.length}帧)');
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
                  isLocal: isLocal,
                  useNative: false,
                  tmpDirPath: tmp.path,
                  delayMs: delayMs,
                  itemName: item.name,
                  item: item,
                ),
              ),
            );
          }
        } else {
          _statusText = '阶段2: 原生顺序硬解';
          _addDebugLog('进入阶段2 原生顺序硬解 (${stage2Remaining.length}帧)');
          _pendingQueue
            ..clear()
            ..addAll(stage2Remaining);
          await Future.wait(
            List.generate(
              workers,
              (wId) => _runWorker(
                sid: sid,
                workerId: wId,
                src: src,
                isLocal: isLocal,
                useNative: useNative,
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
            isLocal: isLocal,
            useNative: useNative,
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
      if (useNative) {
        unawaited(
          _nativeChannel
              .invokeMethod('releasePrefix', {'prefix': 's${sid}_'})
              .catchError((_) {}),
        );
      }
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
    final scalePart = _fixedScaleFilter ??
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
        } catch (_) {}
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
    required bool isLocal,
    required bool useNative,
    required String tmpDirPath,
    required int delayMs,
    required String itemName,
    BrowserItem? item,
  }) async {
    final outPath = p.join(tmpDirPath, '_pxr_seek_preview_w$workerId.jpg');
    final outFile = File(outPath);
    final nativeKey = 's${sid}_w$workerId';
    bool nativeActive = false;
    int nativeFailStreak = 0;

    if (useNative) {
      try {
        final ok = await _nativeChannel.invokeMethod<bool>('initWorker', {
          'key': nativeKey,
          'source': src,
          'isLocal': isLocal,
        });
        nativeActive = ok == true;
        if (!nativeActive && sid == _sessionId) {
          _addDebugLog('W$workerId 原生初始化失败，自动回退 FFmpeg');
        }
      } catch (e) {
        nativeActive = false;
        if (sid == _sessionId) {
          _addDebugLog('W$workerId 原生异常回退 FFmpeg');
        }
      }
    }

    try {
      while (sid == _sessionId && _running && _pendingQueue.isNotEmpty) {
        while (_pausedForBuffering && sid == _sessionId && _running) {
          await Future.delayed(const Duration(milliseconds: 200));
        }
        if (sid != _sessionId || !_running || _pendingQueue.isEmpty) break;

        final idx = _pendingQueue.removeFirst();
        if (_memFrames.containsKey(idx)) continue;
        final tsMs = _timestampMsForIndex(idx);
        final sec = tsMs / 1000.0;
        final sw = Stopwatch()..start();
        Uint8List? bytes;

        // 优先走 libsmb2 (NDK) + FFmpeg 9.1 自定义 AVIO（会话复用、零拷贝分块 LRU、仅解关键帧）
        if (item != null &&
            !isLocal &&
            item.sourceType == MediaSourceType.smb &&
            Smb2AvioService.instance.isEnabled &&
            Platform.isAndroid) {
          final avioRes = await Smb2AvioService.instance.extractKeyframe(
            item: item,
            targetMs: tsMs,
            maxEdge: 240,
            quality: 75,
            useBucket: false,
          );
          if (avioRes != null && avioRes.bytes.length > 300) {
            bytes = avioRes.bytes;
            _avioExtractedCount++;
            _activeEngineLabel = avioRes.source == 'disk_l2'
                ? 'AVIO(L2)'
                : (avioRes.source == 'trickplay' ? 'Trickplay' : 'libsmb2+AVIO');
          }
        }

        if (bytes == null && nativeActive) {
          try {
            final res = await _nativeChannel.invokeMethod<Uint8List>(
              'extractFrame',
              {
                'key': nativeKey,
                'timeUs': tsMs * 1000,
                'maxEdge': 240,
                'quality': 75,
              },
            );
            if (sid != _sessionId || !_running) break;
            if (res != null && res.length > 300) {
              bytes = res;
              nativeFailStreak = 0;
            } else {
              nativeFailStreak++;
              if (nativeFailStreak >= 3) {
                nativeActive = false;
                _addDebugLog('W$workerId 原生连续失败，切换回 FFmpeg');
              }
            }
          } catch (_) {
            nativeFailStreak++;
            if (nativeFailStreak >= 3) {
              nativeActive = false;
            }
          }
        }

        if (bytes == null && !nativeActive && sid == _sessionId && _running) {
          if (await outFile.exists()) {
            await outFile.delete().catchError((_) => outFile);
          }
          final vf = (_useFixedScale ? _fixedScaleFilter : null) ??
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
          _memoryBytes += bytes.length;
          _generatedCount++;
          _dirtyForSpriteSheet = true;
          _lastFrameMs = sw.elapsedMilliseconds;
          _totalExtractMs += _lastFrameMs;
          final kb = (bytes.length / 1024).toStringAsFixed(1);
          final tag = nativeActive ? 'N' : 'F';
          _addDebugLog(
            '$tag$workerId #$idx (${sec.toStringAsFixed(1)}s) ${_lastFrameMs}ms ${kb}KB',
          );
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
      if (useNative) {
        unawaited(
          _nativeChannel
              .invokeMethod('releasePrefix', {'prefix': nativeKey})
              .catchError((_) {}),
        );
      }
    }
  }

  Future<void> stopAndClear() async {
    final prevSid = _sessionId;
    final wasRunning = _running;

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
    _fixedScaleFilter = null;
    _pendingQueue.clear();
    _memFrames.clear();
    _activeVideoDir = null;
    _activeManifestMeta = null;
    _activeItemName = null;
    _dirtyForSpriteSheet = false;
    _usingKeyframeIndex = false;
    _keyframeTimestampsMs = const [];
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
      if (Platform.isAndroid) {
        unawaited(
          _nativeChannel
              .invokeMethod('releasePrefix', {'prefix': 's${prevSid}_'})
              .catchError((_) {}),
        );
      }
      await FFmpegKit.cancel().catchError((_) {});
      final activePid = _activeProbeSessionId;
      _activeProbeSessionId = null;
      if (activePid != null) {
        await FFmpegKit.cancel(activePid).catchError((_) {});
      }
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
      } catch (_) {}
      AppLogger.instance.log(
        'PREVIEW',
        '已停止后台预览抽帧并释放内存（Sprite Sheet 持久化已异步排队，不阻塞退出）',
      );
    }
  }
}
