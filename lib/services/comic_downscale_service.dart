import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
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
  static const MethodChannel _nativeChannel = MethodChannel(
    'com.katyurua.playerxreader/comic_downscale',
  );

  final ValueNotifier<ComicDownscaleDebugStats> debugStats = ValueNotifier(
    const ComicDownscaleDebugStats(),
  );

  int _activeCount = 0;
  final Queue<Completer<void>> _waiters = Queue<Completer<void>>();

  bool _enabled = false;
  bool _nativeEngine = false;
  bool _zeroReencodeNative = false;
  bool _expHighOrderAccel = false;
  ExpHighOrderMode _expHighOrderMode = ExpHighOrderMode.dartOptimized;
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
    _nativeEngine = settings.downscaleNativeEngine;
    _zeroReencodeNative = settings.downscaleZeroReencodeNative;
    _expHighOrderAccel = settings.expHighOrderAccel;
    _expHighOrderMode = settings.expHighOrderMode;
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

  /// 极速读取图像文件头宽高（JPEG/PNG/WebP/GIF），耗时 < 0.1ms，无需解码像素。
  static ({int width, int height})? probeImageDimensions(Uint8List bytes) {
    final len = bytes.length;
    if (len < 12) return null;

    // PNG: 89 50 4E 47 ... IHDR at offset 16..23
    if (bytes[0] == 0x89 && bytes[1] == 0x50 && bytes[2] == 0x4E && bytes[3] == 0x47) {
      if (len >= 24) {
        final w = (bytes[16] << 24) | (bytes[17] << 16) | (bytes[18] << 8) | bytes[19];
        final h = (bytes[20] << 24) | (bytes[21] << 16) | (bytes[22] << 8) | bytes[23];
        if (w > 0 && h > 0) return (width: w, height: h);
      }
      return null;
    }

    // GIF: GIF87a / GIF89a
    if (bytes[0] == 0x47 && bytes[1] == 0x49 && bytes[2] == 0x46) {
      final w = bytes[6] | (bytes[7] << 8);
      final h = bytes[8] | (bytes[9] << 8);
      if (w > 0 && h > 0) return (width: w, height: h);
      return null;
    }

    // WEBP: RIFF....WEBP
    if (bytes[0] == 0x52 && bytes[1] == 0x49 && bytes[2] == 0x46 && bytes[3] == 0x46 &&
        bytes[8] == 0x57 && bytes[9] == 0x45 && bytes[10] == 0x42 && bytes[11] == 0x50) {
      if (len >= 30 && bytes[12] == 0x56 && bytes[13] == 0x50 && bytes[14] == 0x38) {
        if (bytes[15] == 0x58 && len >= 30) {
          // VP8X
          final w = 1 + (bytes[24] | (bytes[25] << 8) | (bytes[26] << 16));
          final h = 1 + (bytes[27] | (bytes[28] << 8) | (bytes[29] << 16));
          if (w > 0 && h > 0) return (width: w, height: h);
        } else if (bytes[15] == 0x4C && len >= 25) {
          // VP8L
          final b0 = bytes[21], b1 = bytes[22], b2 = bytes[23], b3 = bytes[24];
          final w = 1 + (((b1 & 0x3F) << 8) | b0);
          final h = 1 + (((b3 & 0x0F) << 10) | (b2 << 2) | ((b1 & 0xC0) >> 6));
          if (w > 0 && h > 0) return (width: w, height: h);
        } else if (bytes[15] == 0x20 && len >= 30) {
          // VP8
          final w = (bytes[26] | (bytes[27] << 8)) & 0x3FFF;
          final h = (bytes[28] | (bytes[29] << 8)) & 0x3FFF;
          if (w > 0 && h > 0) return (width: w, height: h);
        }
      }
      return null;
    }

    // JPEG: FF D8
    if (bytes[0] == 0xFF && bytes[1] == 0xD8) {
      int i = 2;
      while (i + 4 < len) {
        if (bytes[i] != 0xFF) {
          i++;
          continue;
        }
        while (i < len && bytes[i] == 0xFF) {
          i++;
        }
        if (i >= len) break;
        final marker = bytes[i];
        i++;
        if (marker == 0xD8 || marker == 0xD9 || marker == 0x01 || (marker >= 0xD0 && marker <= 0xD7)) {
          continue;
        }
        if (i + 2 > len) break;
        final segLen = (bytes[i] << 8) | bytes[i + 1];
        if (segLen < 2 || i + segLen > len) break;
        // SOF0..SOF3, SOF5..SOF7, SOF9..SOF11, SOF13..SOF15
        if ((marker >= 0xC0 && marker <= 0xC3) ||
            (marker >= 0xC5 && marker <= 0xC7) ||
            (marker >= 0xC9 && marker <= 0xCB) ||
            (marker >= 0xCD && marker <= 0xCF)) {
          if (segLen >= 7 && i + 7 <= len) {
            final h = (bytes[i + 3] << 8) | bytes[i + 4];
            final w = (bytes[i + 5] << 8) | bytes[i + 6];
            if (w > 0 && h > 0) return (width: w, height: h);
          }
          break;
        }
        i += segLen;
      }
    }
    return null;
  }

  Future<Uint8List?> sharpenBytesNative(
    Uint8List raw,
    List<num> kernel,
    double amount, {
    required bool useGpu,
  }) async {
    if (!Platform.isAndroid || raw.isEmpty) return null;
    try {
      return await _nativeChannel.invokeMethod<Uint8List>(
        'sharpenBytes',
        {
          'bytes': raw,
          'kernel': kernel.map((e) => e.toDouble()).toList(),
          'amount': amount,
          'gpu': useGpu,
        },
      );
    } catch (_) {
      return null;
    }
  }

  Future<Uint8List?> compressThumbnailNative(
    Uint8List raw, {
    int targetShortEdge = 320,
    int quality = 75,
  }) async {
    if (!Platform.isAndroid || raw.isEmpty) return null;
    try {
      final res = await _nativeChannel.invokeMapMethod<String, dynamic>(
        'downscaleBytes',
        {
          'bytes': raw,
          'targetShortEdge': targetShortEdge,
          'nearest': false,
          'multiStage': false,
          'format': 'jpeg',
          'quality': quality,
        },
      );
      if (res != null && (res['downscaled'] as bool? ?? false)) {
        return res['bytes'] as Uint8List?;
      }
      return raw;
    } catch (_) {
      return null;
    }
  }

  Future<Uint8List?> inflateRawAndroid(Uint8List compData, int expectedSize) async {
    if (!Platform.isAndroid || compData.isEmpty) return null;
    try {
      return await _nativeChannel.invokeMethod<Uint8List>(
        'inflateRaw',
        {
          'bytes': compData,
          'expectedSize': expectedSize,
        },
      );
    } catch (_) {
      return null;
    }
  }

  void recordZeroReencodeHit({
    required int srcW,
    required int srcH,
    required int dstW,
    required int dstH,
    required int bytesLen,
    required bool downscaled,
  }) {
    _totalProcessed++;
    _lastProcessMs = 0;
    _totalInputBytes += bytesLen;
    _totalOutputBytes += bytesLen;
    if (downscaled) {
      _downscaledCount++;
      final kb = (bytesLen / 1024).toStringAsFixed(0);
      _addLog('[免重编码] ${srcW}x${srcH}->${dstW}x${dstH} ${kb}K 0ms');
    } else {
      _skippedCount++;
      _addLog('[免重编码] ${srcW}x${srcH} 跳过(未超${_targetShortEdge}p) 0ms');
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
    bool? useNativeEngine,
  }) async {
    _enabled = enabled;
    _targetShortEdge = targetShortEdge;
    _algorithm = algorithm;
    _format = format;
    _quality = quality;
    _concurrency = concurrency;
    if (useNativeEngine != null) {
      _nativeEngine = useNativeEngine;
    }
    if (!enabled || raw.isEmpty) {
      _emitStats();
      return raw;
    }

    // 极速头部预检：<0.1ms 判断未超目标短边时直接跳过，避免无意义像素解码
    final probed = probeImageDimensions(raw);
    if (probed != null && min(probed.width, probed.height) <= targetShortEdge) {
      _totalProcessed++;
      _skippedCount++;
      _lastProcessMs = 0;
      _totalInputBytes += raw.length;
      _totalOutputBytes += raw.length;
      _addLog('${probed.width}x${probed.height} 跳过(未超${targetShortEdge}p) 0ms');
      return raw;
    }

    await _acquire(concurrency);
    final sw = Stopwatch()..start();
    try {
      final isHighOrder = algorithm == ComicDownscaleAlgorithm.bicubic ||
          algorithm == ComicDownscaleAlgorithm.lanczos;
      final allowNativeMultiStage = isHighOrder &&
          _expHighOrderAccel &&
          _expHighOrderMode == ExpHighOrderMode.nativeMultiStage &&
          Platform.isAndroid;
      final allowNative = ((_nativeEngine && !isHighOrder) || allowNativeMultiStage) &&
          Platform.isAndroid;

      if (allowNative) {
        try {
          final nativeRes = await _nativeChannel.invokeMapMethod<String, dynamic>(
            'downscaleBytes',
            {
              'bytes': raw,
              'targetShortEdge': targetShortEdge,
              'nearest': algorithm == ComicDownscaleAlgorithm.nearest,
              'multiStage': allowNativeMultiStage,
              'format': format.name,
              'quality': quality.clamp(30, 100),
            },
          );
          if (nativeRes != null) {
            sw.stop();
            final ms = sw.elapsedMilliseconds;
            final downscaled = nativeRes['downscaled'] as bool? ?? false;
            final srcW = (nativeRes['srcW'] as num?)?.toInt() ?? 0;
            final srcH = (nativeRes['srcH'] as num?)?.toInt() ?? 0;
            final dstW = (nativeRes['dstW'] as num?)?.toInt() ?? 0;
            final dstH = (nativeRes['dstH'] as num?)?.toInt() ?? 0;
            final outBytes = (nativeRes['bytes'] as Uint8List?) ?? raw;

            _totalProcessed++;
            _lastProcessMs = ms;
            _totalProcessMs += ms;
            _totalInputBytes += raw.length;
            _totalOutputBytes += outBytes.length;
            if (downscaled) {
              _downscaledCount++;
              final inKb = (raw.length / 1024).toStringAsFixed(0);
              final outKb = (outBytes.length / 1024).toStringAsFixed(0);
              _addLog('[原生] ${srcW}x${srcH}->${dstW}x${dstH} ${inKb}K->${outKb}K ${ms}ms');
            } else {
              _skippedCount++;
              final sz = srcW > 0 ? '${srcW}x$srcH' : '未知尺寸';
              _addLog('[原生] $sz 跳过(未超${targetShortEdge}p) ${ms}ms');
            }
            return outBytes;
          }
        } catch (e) {
          _addLog('原生降采样回退Dart: $e');
        }
      }

      final useFastDart = isHighOrder &&
          _expHighOrderAccel &&
          _expHighOrderMode == ExpHighOrderMode.dartOptimized;
      final res = await _runInIsolate(
        raw,
        targetShortEdge,
        algorithm.index,
        format.index,
        quality.clamp(30, 100),
        useFastDart,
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
        _addLog('[Dart] ${res.srcW}x${res.srcH}->${res.dstW}x${res.dstH} ${inKb}K->${outKb}K ${ms}ms');
      } else {
        _skippedCount++;
        final sz = res.srcW > 0 ? '${res.srcW}x${res.srcH}' : '未知尺寸';
        _addLog('[Dart] $sz 跳过(未超${targetShortEdge}p) ${ms}ms');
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
    bool fastHighOrder,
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
          resized = fastHighOrder
              ? _fastSeparableResize(decoded, newW, newH, radius: 2.0, useLanczos: false)
              : img.copyResize(
                  decoded,
                  width: newW,
                  height: newH,
                  interpolation: img.Interpolation.cubic,
                );
          break;
        case ComicDownscaleAlgorithm.lanczos:
          resized = fastHighOrder
              ? _fastSeparableResize(decoded, newW, newH, radius: 3.0, useLanczos: true)
              : _lanczos3Resize(decoded, newW, newH);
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


  static double _catmullRomKernel(double x) {
    final ax = x.abs();
    if (ax < 1.0) {
      return (1.5 * ax - 2.5) * ax * ax + 1.0;
    } else if (ax < 2.0) {
      return ((-0.5 * ax + 2.5) * ax - 4.0) * ax + 2.0;
    }
    return 0.0;
  }

  /// 连续内存缓冲区 + 预计算 Float32List 权重表的高阶可分离缩放（比 getPixel 快 4~6 倍）。
  static img.Image _fastSeparableResize(
    img.Image src,
    int dstW,
    int dstH, {
    required double radius,
    required bool useLanczos,
  }) {
    final srcW = src.width;
    final srcH = src.height;
    final rgba = src.convert(numChannels: 4);
    final srcBytes = rgba.getBytes(order: img.ChannelOrder.rgba);
    final horizBytes = Uint8List(dstW * srcH * 4);

    final xRatio = srcW / dstW;
    final xScale = xRatio > 1.0 ? 1.0 / xRatio : 1.0;
    final xRad = radius / xScale;

    for (int dx = 0; dx < dstW; dx++) {
      final center = (dx + 0.5) * xRatio - 0.5;
      final left = max(0, (center - xRad).floor());
      final right = min(srcW - 1, (center + xRad).ceil());
      final count = right - left + 1;
      final weights = Float32List(count);
      double wSum = 0.0;
      for (int i = 0; i < count; i++) {
        final dist = (left + i - center) * xScale;
        final w = useLanczos ? _lanczosKernel(dist) : _catmullRomKernel(dist);
        weights[i] = w;
        wSum += w;
      }
      if (wSum > 0) {
        final inv = 1.0 / wSum;
        for (int i = 0; i < count; i++) {
          weights[i] *= inv;
        }
      }

      for (int sy = 0; sy < srcH; sy++) {
        double r = 0, g = 0, b = 0, a = 0;
        int sIdx = (sy * srcW + left) * 4;
        for (int i = 0; i < count; i++) {
          final w = weights[i];
          r += srcBytes[sIdx] * w;
          g += srcBytes[sIdx + 1] * w;
          b += srcBytes[sIdx + 2] * w;
          a += srcBytes[sIdx + 3] * w;
          sIdx += 4;
        }
        final dIdx = (sy * dstW + dx) * 4;
        horizBytes[dIdx] = r.round().clamp(0, 255);
        horizBytes[dIdx + 1] = g.round().clamp(0, 255);
        horizBytes[dIdx + 2] = b.round().clamp(0, 255);
        horizBytes[dIdx + 3] = a.round().clamp(0, 255);
      }
    }

    final dst = img.Image(width: dstW, height: dstH, numChannels: 4);
    final dstBytes = dst.getBytes(order: img.ChannelOrder.rgba);
    final yRatio = srcH / dstH;
    final yScale = yRatio > 1.0 ? 1.0 / yRatio : 1.0;
    final yRad = radius / yScale;
    final rowStride = dstW * 4;

    for (int dy = 0; dy < dstH; dy++) {
      final center = (dy + 0.5) * yRatio - 0.5;
      final top = max(0, (center - yRad).floor());
      final bottom = min(srcH - 1, (center + yRad).ceil());
      final count = bottom - top + 1;
      final weights = Float32List(count);
      double wSum = 0.0;
      for (int i = 0; i < count; i++) {
        final dist = (top + i - center) * yScale;
        final w = useLanczos ? _lanczosKernel(dist) : _catmullRomKernel(dist);
        weights[i] = w;
        wSum += w;
      }
      if (wSum > 0) {
        final inv = 1.0 / wSum;
        for (int i = 0; i < count; i++) {
          weights[i] *= inv;
        }
      }

      for (int dx = 0; dx < dstW; dx++) {
        double r = 0, g = 0, b = 0, a = 0;
        int hIdx = top * rowStride + dx * 4;
        for (int i = 0; i < count; i++) {
          final w = weights[i];
          r += horizBytes[hIdx] * w;
          g += horizBytes[hIdx + 1] * w;
          b += horizBytes[hIdx + 2] * w;
          a += horizBytes[hIdx + 3] * w;
          hIdx += rowStride;
        }
        final dIdx = dy * rowStride + dx * 4;
        dstBytes[dIdx] = r.round().clamp(0, 255);
        dstBytes[dIdx + 1] = g.round().clamp(0, 255);
        dstBytes[dIdx + 2] = b.round().clamp(0, 255);
        dstBytes[dIdx + 3] = a.round().clamp(0, 255);
      }
    }
    return dst;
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
