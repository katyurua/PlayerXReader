import 'dart:async';
import 'dart:collection';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:image/image.dart' as img;

import '../models/comic_settings.dart';

/// 漫画图像自动 Downscale 服务：
/// 从网络/本地拿到源文件后第一时间判断短边是否超过目标分辨率，
/// 超过则按指定算法在独立 Isolate 中受控并发降采样后再进入缓存或渲染流程。
class ComicDownscaleService {
  ComicDownscaleService._();

  static final ComicDownscaleService instance = ComicDownscaleService._();

  int _activeCount = 0;
  final Queue<Completer<void>> _waiters = Queue<Completer<void>>();

  Future<void> _acquire(int maxConcurrent) async {
    final limit = maxConcurrent.clamp(1, 6);
    if (_activeCount < limit) {
      _activeCount++;
      return;
    }
    final c = Completer<void>();
    _waiters.addLast(c);
    await c.future;
  }

  void _release(int maxConcurrent) {
    final limit = maxConcurrent.clamp(1, 6);
    if (_waiters.isNotEmpty && _activeCount <= limit) {
      final next = _waiters.removeFirst();
      next.complete();
      return;
    }
    _activeCount = max(0, _activeCount - 1);
    while (_waiters.isNotEmpty && _activeCount < limit) {
      _activeCount++;
      _waiters.removeFirst().complete();
    }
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
    if (!enabled || raw.isEmpty) return raw;
    await _acquire(concurrency);
    try {
      return await _runInIsolate(
        raw,
        targetShortEdge,
        algorithm.index,
        format.index,
        quality.clamp(30, 100),
      );
    } finally {
      _release(concurrency);
    }
  }

  static Future<Uint8List> _runInIsolate(
    Uint8List raw,
    int targetShortEdge,
    int algoIndex,
    int formatIndex,
    int quality,
  ) {
    return Isolate.run(() {
      final decoded = img.decodeImage(raw);
      if (decoded == null) return raw;
      final shortEdge = min(decoded.width, decoded.height);
      if (shortEdge <= targetShortEdge) return raw;

      final scale = targetShortEdge / shortEdge;
      final newW = max(1, (decoded.width * scale).round());
      final newH = max(1, (decoded.height * scale).round());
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
      if (usePng) {
        return Uint8List.fromList(img.encodePng(resized));
      }
      return Uint8List.fromList(img.encodeJpg(resized, quality: quality));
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
