import 'dart:async';
import 'dart:collection';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:image/image.dart' as img;

import '../models/comic_settings.dart';

class ComicDownscaleDebugStats {
  final bool enabled;
  final int targetShortEdge;
  final ComicDownscaleAlgorithm algorithm;
  final ComicDownscaleFormat format;
  final int quality;
  final int concurrency;
  final int activeTasks;
  final int waitingTasks;
  final int totalProcessed;
  final int downscaledCount;
  final int skippedCount;
  final int totalInputBytes;
  final int totalOutputBytes;
  final double avgProcessMs;
  final int lastProcessMs;
  final List<String> logs;

  const ComicDownscaleDebugStats({
    this.enabled = false,
    this.targetShortEdge = 1080,
    this.algorithm = ComicDownscaleAlgorithm.linear,
    this.format = ComicDownscaleFormat.jpeg,
    this.quality = 70,
    this.concurrency = 2,
    this.activeTasks = 0,
    this.waitingTasks = 0,
    this.totalProcessed = 0,
    this.downscaledCount = 0,
    this.skippedCount = 0,
    this.totalInputBytes = 0,
    this.totalOutputBytes = 0,
    this.avgProcessMs = 0,
    this.lastProcessMs = 0,
    this.logs = const [],
  });
}

/// 漫画图像自动 Downscale 服务：
/// 从网络/本地拿到源文件后第一时间判断短边是否超过目标分辨率，
/// 超过则按指定算法在独立 Isolate 中受控并发降采样后再进入缓存或渲染流程。
class ComicDownscaleService {
  ComicDownscaleService._();

  static final ComicDownscaleService instance = ComicDownscaleService._();

  final ValueNotifier<ComicDownscaleDebugStats> debugStats = ValueNotifier(
    const ComicDownscaleDebugStats(),
  );

  int _activeCount = 0;
  final Queue<Completer<void>> _waiters = Queue<Completer<void>>();

  bool _enabled = false;
  int _targetShortEdge = 1080;
  ComicDownscaleAlgorithm _algorithm = ComicDownscaleAlgorithm.linear;
  ComicDownscaleFormat _format = ComicDownscaleFormat.jpeg;
  int _quality = 70;
  int _concurrency = 2;

  int _totalProcessed = 0;
  int _downscaledCount = 0;
  int _skippedCount = 0;
  int _totalInputBytes = 0;
  int _totalOutputBytes = 0;
  int _totalProcessMs = 0;
  int _lastProcessMs = 0;
  final List<String> _recentLogs = [];

  void syncConfig(ComicSettings settings) {
    _enabled = settings.autoDownscale;
    _targetShortEdge = settings.downscaleShortEdge;
    _algorithm = settings.downscaleAlgorithm;
    _format = settings.downscaleFormat;
    _quality = settings.downscaleQuality;
    _concurrency = settings.downscaleConcurrency;
    _emitStats();
  }

  void resetStats() {
    _totalProcessed = 0;
    _downscaledCount = 0;
    _skippedCount = 0;
    _totalInputBytes = 0;
    _totalOutputBytes = 0;
    _totalProcessMs = 0;
    _lastProcessMs = 0;
    _recentLogs.clear();
    _emitStats();
  }

  void _addLog(String msg) {
    final now = DateTime.now();
    final hh = now.hour.toString().padLeft(2, '0');
    final mm = now.minute.toString().padLeft(2, '0');
    final ss = now.second.toString().padLeft(2, '0');
    _recentLogs.add('[$hh:$mm:$ss] $msg');
    if (_recentLogs.length > 7) {
      _recentLogs.removeAt(0);
    }
    _emitStats();
  }

  void _emitStats() {
    final avgMs = _totalProcessed > 0 ? _totalProcessMs / _totalProcessed : 0.0;
    debugStats.value = ComicDownscaleDebugStats(
      enabled: _enabled,
      targetShortEdge: _targetShortEdge,
      algorithm: _algorithm,
      format: _format,
      quality: _quality,
      concurrency: _concurrency,
      activeTasks: _activeCount,
      waitingTasks: _waiters.length,
      totalProcessed: _totalProcessed,
      downscaledCount: _downscaledCount,
      skippedCount: _skippedCount,
      totalInputBytes: _totalInputBytes,
      totalOutputBytes: _totalOutputBytes,
      avgProcessMs: avgMs,
      lastProcessMs: _lastProcessMs,
      logs: List.unmodifiable(_recentLogs),
    );
  }

  Future<void> _acquire(int maxConcurrent) async {
    final limit = maxConcurrent.clamp(1, 6);
    if (_activeCount < limit) {
      _activeCount++;
      _emitStats();
      return;
    }
    final c = Completer<void>();
    _waiters.addLast(c);
    _emitStats();
    await c.future;
  }

  void _release(int maxConcurrent) {
    final limit = maxConcurrent.clamp(1, 6);
    if (_waiters.isNotEmpty && _activeCount <= limit) {
      final next = _waiters.removeFirst();
      next.complete();
      _emitStats();
      return;
    }
    _activeCount = max(0, _activeCount - 1);
    while (_waiters.isNotEmpty && _activeCount < limit) {
      _activeCount++;
      _waiters.removeFirst().complete();
    }
    _emitStats();
  }

  Future<Uint8List> processIfNeeded(
    Uint8List raw, {
    required bool enabled,
    required int targetShortEdge,
    required ComicDownscaleAlgorithm algorithm,
    required int concurrency,
    ComicDownscaleFormat format = ComicDownscaleFormat.jpeg,
    int quality = 70,
  }) async {
    _enabled = enabled;
    _targetShortEdge = targetShortEdge;
    _algorithm = algorithm;
    _format = format;
    _quality = quality;
    _concurrency = concurrency;
    if (!enabled || raw.isEmpty) {
      _emitStats();
      return raw;
    }

    await _acquire(concurrency);
    final sw = Stopwatch()..start();
    try {
      final res = await _runInIsolate(
        raw,
        targetShortEdge,
        algorithm.index,
        format.index,
        quality.clamp(30, 100),
      );
      sw.stop();
      final ms = sw.elapsedMilliseconds;
      _totalProcessed++;
      _lastProcessMs = ms;
      _totalProcessMs += ms;
      _totalInputBytes += raw.length;
      _totalOutputBytes += res.bytes.length;
      if (res.downscaled) {
        _downscaledCount++;
        final inKb = (raw.length / 1024).toStringAsFixed(0);
        final outKb = (res.bytes.length / 1024).toStringAsFixed(0);
        _addLog('${res.srcW}x${res.srcH}->${res.dstW}x${res.dstH} ${inKb}K->${outKb}K ${ms}ms');
      } else {
        _skippedCount++;
        final sz = res.srcW > 0 ? '${res.srcW}x${res.srcH}' : '未知尺寸';
        _addLog('$sz 跳过(未超${targetShortEdge}p) ${ms}ms');
      }
      return res.bytes;
    } finally {
      _release(concurrency);
    }
  }

  static Future<({Uint8List bytes, int srcW, int srcH, int dstW, int dstH, bool downscaled})>
      _runInIsolate(
    Uint8List raw,
    int targetShortEdge,
    int algoIndex,
    int formatIndex,
    int quality,
  ) {
    return Isolate.run(() {
      final decoded = img.decodeImage(raw);
      if (decoded == null) {
        return (bytes: raw, srcW: 0, srcH: 0, dstW: 0, dstH: 0, downscaled: false);
      }
      final srcW = decoded.width;
      final srcH = decoded.height;
      final shortEdge = min(srcW, srcH);
      if (shortEdge <= targetShortEdge) {
        return (
          bytes: raw,
          srcW: srcW,
          srcH: srcH,
          dstW: srcW,
          dstH: srcH,
          downscaled: false,
        );
      }

      final scale = targetShortEdge / shortEdge;
      final newW = max(1, (srcW * scale).round());
      final newH = max(1, (srcH * scale).round());
      final algo = ComicDownscaleAlgorithm.values[algoIndex];

      final img.Image resized;
      switch (algo) {
        case ComicDownscaleAlgorithm.nearest:
          resized = img.copyResize(
            decoded,
            width: newW,
            height: newH,
            interpolation: img.Interpolation.nearest,
          );
          break;
        case ComicDownscaleAlgorithm.linear:
          resized = img.copyResize(
            decoded,
            width: newW,
            height: newH,
            interpolation: img.Interpolation.linear,
          );
          break;
        case ComicDownscaleAlgorithm.bicubic:
          resized = img.copyResize(
            decoded,
            width: newW,
            height: newH,
            interpolation: img.Interpolation.cubic,
          );
          break;
        case ComicDownscaleAlgorithm.lanczos:
          resized = _lanczos3Resize(decoded, newW, newH);
          break;
      }

      final fmt = ComicDownscaleFormat.values[formatIndex];
      bool usePng = fmt == ComicDownscaleFormat.png;
      if (fmt == ComicDownscaleFormat.auto && resized.numChannels == 4) {
        for (final p in resized) {
          if (p.a < 255) {
            usePng = true;
            break;
          }
        }
      }
      final outBytes = usePng
          ? Uint8List.fromList(img.encodePng(resized))
          : Uint8List.fromList(img.encodeJpg(resized, quality: quality));
      return (
        bytes: outBytes,
        srcW: srcW,
        srcH: srcH,
        dstW: newW,
        dstH: newH,
        downscaled: true,
      );
    });
  }

  static double _lanczosKernel(double x) {
    const a = 3.0;
    final ax = x.abs();
    if (ax < 1e-6) return 1.0;
    if (ax >= a) return 0.0;
    final pix = pi * ax;
    return (a * sin(pix) * sin(pix / a)) / (pix * pix);
  }

  /// 可分离 2-Pass Lanczos-3 降采样：先水平重采样再垂直重采样。
  static img.Image _lanczos3Resize(img.Image src, int dstW, int dstH) {
    final srcW = src.width;
    final srcH = src.height;
    final horiz = img.Image(width: dstW, height: srcH, numChannels: 4);
    final xRatio = srcW / dstW;
    final xScale = xRatio > 1.0 ? 1.0 / xRatio : 1.0;
    final xRadius = 3.0 / xScale;

    for (int dx = 0; dx < dstW; dx++) {
      final center = (dx + 0.5) * xRatio - 0.5;
      final left = max(0, (center - xRadius).floor());
      final right = min(srcW - 1, (center + xRadius).ceil());
      final weights = <double>[];
      double wSum = 0;
      for (int sx = left; sx <= right; sx++) {
        final w = _lanczosKernel((sx - center) * xScale);
        weights.add(w);
        wSum += w;
      }
      for (int sy = 0; sy < srcH; sy++) {
        double r = 0, g = 0, b = 0, a = 0;
        for (int i = 0; i < weights.length; i++) {
          final px = src.getPixel(left + i, sy);
          final w = weights[i];
          r += px.r * w;
          g += px.g * w;
          b += px.b * w;
          a += px.a * w;
        }
        if (wSum > 0) {
          r /= wSum;
          g /= wSum;
          b /= wSum;
          a /= wSum;
        }
        horiz.setPixelRgba(
          dx,
          sy,
          r.round().clamp(0, 255),
          g.round().clamp(0, 255),
          b.round().clamp(0, 255),
          a.round().clamp(0, 255),
        );
      }
    }

    final dst = img.Image(width: dstW, height: dstH, numChannels: 4);
    final yRatio = srcH / dstH;
    final yScale = yRatio > 1.0 ? 1.0 / yRatio : 1.0;
    final yRadius = 3.0 / yScale;

    for (int dy = 0; dy < dstH; dy++) {
      final center = (dy + 0.5) * yRatio - 0.5;
      final top = max(0, (center - yRadius).floor());
      final bottom = min(srcH - 1, (center + yRadius).ceil());
      final weights = <double>[];
      double wSum = 0;
      for (int sy = top; sy <= bottom; sy++) {
        final w = _lanczosKernel((sy - center) * yScale);
        weights.add(w);
        wSum += w;
      }
      for (int dx = 0; dx < dstW; dx++) {
        double r = 0, g = 0, b = 0, a = 0;
        for (int i = 0; i < weights.length; i++) {
          final px = horiz.getPixel(dx, top + i);
          final w = weights[i];
          r += px.r * w;
          g += px.g * w;
          b += px.b * w;
          a += px.a * w;
        }
        if (wSum > 0) {
          r /= wSum;
          g /= wSum;
          b /= wSum;
          a /= wSum;
        }
        dst.setPixelRgba(
          dx,
          dy,
          r.round().clamp(0, 255),
          g.round().clamp(0, 255),
          b.round().clamp(0, 255),
          a.round().clamp(0, 255),
        );
      }
    }
    return dst;
  }
}
