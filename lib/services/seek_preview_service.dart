import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:ffmpeg_kit_flutter_new/ffmpeg_kit.dart';
import 'package:ffmpeg_kit_flutter_new/return_code.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../models/browser_item.dart';
import '../models/playback_settings.dart';
import 'app_logger.dart';
import 'smb_stream_proxy.dart';

/// 进度条拖动预览服务（240p 全内存分层预生成）。
///
/// 1. 采样规则：时长 <= 1000s 按 1s/帧生成；> 1000s 均分 1000 帧（严格 <= 1000 帧）。
/// 2. 分层采样顺序：O(N log N) 二分步长（如 1000 帧先取 0,100,200...900，
///    再取 50,150...950，再取 25,75... 直到步长 1），开播几秒内即可铺满全片锚点。
/// 3. 支持保守/均衡/激进三档并发速度，退出播放时立即 cancel FFmpeg 并清空内存。
class SeekPreviewService {
  SeekPreviewService._();

  static final SeekPreviewService instance = SeekPreviewService._();

  static const int maxFrames = 1000;

  int _sessionId = 0;
  bool _running = false;
  bool _pausedForBuffering = false;

  double _intervalSec = 1.0;
  int _totalFrames = 0;
  int _durationMs = 0;
  final Map<int, Uint8List> _memFrames = {};
  final Queue<int> _pendingQueue = Queue<int>();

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

  Future<void> startForVideo({
    required BrowserItem item,
    required int durationMs,
    required SeekPreviewLevel level,
  }) async {
    await stopAndClear();
    if (!item.isVideo || level == SeekPreviewLevel.off || durationMs <= 2000) {
      return;
    }

    final sid = ++_sessionId;
    _running = true;
    _configureSchedule(durationMs);
    _pendingQueue
      ..clear()
      ..addAll(_buildHierarchicalOrder(_totalFrames));

    final (workers, delayMs, startupDelayMs) = _levelParams(level);
    AppLogger.instance.log(
      'PREVIEW',
      '启动拖动预览(${level.name}, $workers路): ${item.name}, 总帧数=$_totalFrames, 间隔=${_intervalSec.toStringAsFixed(2)}s',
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
      (wId) => _runWorker(sid, wId, src, tmp.path, delayMs, item.name),
    );
    await Future.wait(workerFutures);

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

        // 最小开销 FFmpeg 参数：单线程、极小探测、仅关键帧、快速双线性 240p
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
      try {
        final tmp = await getTemporaryDirectory();
        for (int w = 0; w < 3; w++) {
          final f = File(p.join(tmp.path, '_pxr_seek_preview_w$w.jpg'));
          if (await f.exists()) {
            await f.delete().catchError((_) => f);
          }
        }
      } catch (_) {}
    }
  }
}
