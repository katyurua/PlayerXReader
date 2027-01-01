import 'dart:async';
import 'dart:math' as math;
import 'dart:isolate';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:image/image.dart' as img;

import '../l10n/l10n_ext.dart';
import '../models/comic_settings.dart';
import '../services/comic_downscale_service.dart';
import '../services/streaming_zip_reader.dart';

/// 原生漫画/图片单页渲染组件：支持同步内存命中、异步拉取、可选锐化滤镜、比例预占位与错误重试。
class StreamingComicPage extends StatefulWidget {
  final ComicPageSource reader;
  final int pageIndex;
  final BoxFit fit;
  final FilterQuality filterQuality;
  final ComicSettings settings;
  final int? decodeWidth;

  const StreamingComicPage({
    super.key,
    required this.reader,
    required this.pageIndex,
    required this.fit,
    required this.filterQuality,
    required this.settings,
    this.decodeWidth,
  });

  @override
  State<StreamingComicPage> createState() => _StreamingComicPageState();
}

class _StreamingComicPageState extends State<StreamingComicPage> {
  static final Map<String, double> _aspectRatios = {};
  static final Map<String, Uint8List> _sharpenCache = {};
  Uint8List? _syncBytes;
  Future<({Uint8List? bytes, String? error})>? _future;
  bool _recordedZeroReencode = false;

  String get _ratioKey => '${widget.reader.sourceKey}:${widget.pageIndex}';
  String get _sharpenKey =>
      '$_ratioKey:${widget.settings.sharpenFilter.name}:${widget.settings.sharpenStrength.toStringAsFixed(1)}';

  @override
  void initState() {
    super.initState();
    _initData();
  }

  void _initData() {
    if (widget.settings.sharpenEnabled) {
      final sharp = _sharpenCache[_sharpenKey];
      if (sharp != null) {
        _syncBytes = sharp;
        _future = null;
        return;
      }
    } else {
      final cached = widget.reader.getCachedPageSync(widget.pageIndex);
      if (cached != null) {
        _syncBytes = cached;
        _future = null;
        _recordRatio(cached);
        return;
      }
    }
    _recordedZeroReencode = false;
    _syncBytes = null;
    _future = _loadProcessed();
  }

  @override
  void didUpdateWidget(covariant StreamingComicPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.reader != widget.reader ||
        oldWidget.pageIndex != widget.pageIndex ||
        oldWidget.settings.sharpenEnabled != widget.settings.sharpenEnabled ||
        oldWidget.settings.sharpenFilter != widget.settings.sharpenFilter ||
        oldWidget.settings.sharpenStrength != widget.settings.sharpenStrength ||
        oldWidget.settings.expSharpenAccel != widget.settings.expSharpenAccel ||
        oldWidget.settings.expSharpenMode != widget.settings.expSharpenMode ||
        oldWidget.settings.autoDownscale != widget.settings.autoDownscale ||
        oldWidget.settings.downscaleShortEdge != widget.settings.downscaleShortEdge ||
        oldWidget.settings.downscaleZeroReencodeNative != widget.settings.downscaleZeroReencodeNative) {
      _initData();
    }
  }

  void _recordRatio(Uint8List bytes) {
    if (_aspectRatios.containsKey(_ratioKey)) return;
    () async {
      try {
        final buf = await ui.ImmutableBuffer.fromUint8List(bytes);
        final desc = await ui.ImageDescriptor.encoded(buf);
        if (desc.height > 0) {
          _aspectRatios[_ratioKey] = desc.width / desc.height;
        }
        desc.dispose();
        buf.dispose();
      } catch (e) {
        debugPrint('[STREAMING_COMIC_PAGE] 捕获异常(L105): $e');
      }
    }();
  }

  static Future<Uint8List> _sharpenInIsolate(
    Uint8List raw,
    List<num> kernel,
    double amount,
  ) {
    return Isolate.run(() {
      final decoded = img.decodeImage(raw);
      if (decoded == null) return raw;
      final out = img.convolution(decoded, filter: kernel, amount: amount);
      return Uint8List.fromList(img.encodeJpg(out, quality: 92));
    });
  }

  Future<({Uint8List? bytes, String? error})> _loadProcessed() async {
    final skipReencode = widget.settings.autoDownscale && widget.settings.downscaleZeroReencodeNative;
    final res = await widget.reader.getPageResult(widget.pageIndex, skipDownscaleReencode: skipReencode);
    final raw = res.bytes;
    if (raw == null) return (bytes: null, error: res.error ?? '图片加载失败');
    _recordRatio(raw);
    if (!widget.settings.sharpenEnabled) return (bytes: raw, error: null);
    final kernel = widget.settings.sharpenFilter.kernel;
    final amount = widget.settings.sharpenStrength;
    Uint8List? nativeOut;
    if (widget.settings.expSharpenAccel) {
      nativeOut = await ComicDownscaleService.instance.sharpenBytesNative(
        raw,
        kernel,
        amount,
        useGpu: widget.settings.expSharpenMode == ExpSharpenMode.nativeGpu,
      );
    }
    final result = nativeOut ?? await _sharpenInIsolate(raw, kernel, amount);
    if (_sharpenCache.length > 24) {
      _sharpenCache.remove(_sharpenCache.keys.first);
    }
    _sharpenCache[_sharpenKey] = result;
    return (bytes: result, error: null);
  }

  Widget _buildPlaceholder() {
    final ratio = widget.reader.pageRatios[widget.pageIndex] ??
        _aspectRatios[_ratioKey] ??
        0.707;
    if (widget.fit == BoxFit.fitWidth) {
      return AspectRatio(
        aspectRatio: ratio,
        child: const Center(
          child: CircularProgressIndicator(color: Colors.white54),
        ),
      );
    }
    return const SizedBox(
      height: 320,
      child: Center(
        child: CircularProgressIndicator(color: Colors.white54),
      ),
    );
  }

  Widget _buildErrorBox(String reason) {
    return Padding(
      padding: const EdgeInsets.all(24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Icon(Icons.broken_image_outlined,
              color: Colors.redAccent, size: 42),
          const SizedBox(height: 10),
          Text(
            context.l10n.pageLoadFailed(widget.pageIndex + 1, reason),
            textAlign: TextAlign.center,
            style: const TextStyle(color: Colors.redAccent, fontSize: 13),
          ),
          const SizedBox(height: 12),
          OutlinedButton.icon(
            onPressed: () {
              setState(() {
                _syncBytes = null;
                _future = _loadProcessed();
              });
            },
            icon: const Icon(Icons.refresh_rounded, size: 18),
            label: Text(context.l10n.retry),
          ),
        ],
      ),
    );
  }

  Widget _buildMemoryImage(Uint8List bytes) {
    int? effectiveCacheWidth = widget.decodeWidth;
    if (widget.settings.autoDownscale && widget.settings.downscaleZeroReencodeNative) {
      final dims = ComicDownscaleService.probeImageDimensions(bytes);
      if (dims != null) {
        final shortEdge = math.min(dims.width, dims.height);
        final targetShort = widget.settings.downscaleShortEdge;
        if (shortEdge > targetShort) {
          final dstW = math.max(1, (dims.width * targetShort / shortEdge).round());
          final dstH = math.max(1, (dims.height * targetShort / shortEdge).round());
          effectiveCacheWidth = effectiveCacheWidth != null
              ? math.min(effectiveCacheWidth, dstW)
              : dstW;
          if (!_recordedZeroReencode) {
            _recordedZeroReencode = true;
            ComicDownscaleService.instance.recordZeroReencodeHit(
              srcW: dims.width,
              srcH: dims.height,
              dstW: dstW,
              dstH: dstH,
              bytesLen: bytes.length,
              downscaled: true,
            );
          }
        } else if (!_recordedZeroReencode) {
          _recordedZeroReencode = true;
          ComicDownscaleService.instance.recordZeroReencodeHit(
            srcW: dims.width,
            srcH: dims.height,
            dstW: dims.width,
            dstH: dims.height,
            bytesLen: bytes.length,
            downscaled: false,
          );
        }
      }
    }
    final dims = ComicDownscaleService.probeImageDimensions(bytes);
    if (dims != null && dims.height > 0) {
      _aspectRatios[_ratioKey] = dims.width / dims.height;
    }
    final imgWidget = Image.memory(
      bytes,
      fit: widget.fit,
      cacheWidth: effectiveCacheWidth,
      filterQuality: widget.filterQuality,
      gaplessPlayback: true,
      frameBuilder: (ctx, child, frame, wasSynchronouslyLoaded) {
        if (wasSynchronouslyLoaded || frame != null) return child;
        return Container(color: const Color(0xFF141414));
      },
      errorBuilder: (_, error, __) => _buildErrorBox(context.l10n.imageDecodeFailed(error.toString())),
    );
    if (widget.fit == BoxFit.fitWidth) {
      final ratio = (dims != null && dims.height > 0)
          ? (dims.width / dims.height)
          : (widget.reader.pageRatios[widget.pageIndex] ?? _aspectRatios[_ratioKey] ?? 0.707);
      return AspectRatio(
        aspectRatio: ratio,
        child: imgWidget,
      );
    }
    return imgWidget;
  }

  @override
  Widget build(BuildContext context) {
    if (_syncBytes != null) {
      return _buildMemoryImage(_syncBytes!);
    }
    return FutureBuilder<({Uint8List? bytes, String? error})>(
      future: _future,
      builder: (context, snap) {
        if (snap.connectionState != ConnectionState.done) {
          return _buildPlaceholder();
        }
        final res = snap.data;
        if (res != null && res.bytes != null) {
          return _buildMemoryImage(res.bytes!);
        }
        return _buildErrorBox(
          res?.error ?? (snap.error?.toString() ?? context.l10n.imageLoadFailedDefault),
        );
      },
    );
  }
}
