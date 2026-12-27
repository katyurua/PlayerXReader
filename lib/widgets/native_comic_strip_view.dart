import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../models/comic_settings.dart';
import '../services/comic_downscale_service.dart';
import '../services/streaming_zip_reader.dart';
import 'streaming_comic_page.dart';

/// 极致性能优化的 Flutter 原生条漫阅读引擎：
/// - 独立管理 ScrollController 与缩放状态，避免父页面 setState 导致滚动位置回跳；
/// - 方向感知异步预取 + GPU 纹理预解码（前方 6 页 / 后方 2 页），精确对齐 decodeWidth 实现 100% ImageCache 命中；
/// - 动态清理离屏 GlobalKey 保持 O(可见页) 页码追踪，4.5 屏预缓存消除快速滑动白屏；
/// - 阅读期间临时扩容 ImageCache 至 256MB/120 张，大幅降低大图反复淘汰重解码。
class NativeComicStripView extends StatefulWidget {
  final ComicPageSource reader;
  final int initialPage;
  final ComicSettings settings;
  final ValueChanged<int> onPageChanged;
  final void Function(Offset globalPosition, Size screenSize) onTap;

  const NativeComicStripView({
    super.key,
    required this.reader,
    required this.initialPage,
    required this.settings,
    required this.onPageChanged,
    required this.onTap,
  });

  @override
  State<NativeComicStripView> createState() => NativeComicStripViewState();
}

class NativeComicStripViewState extends State<NativeComicStripView> {
  final ScrollController _scrollCtrl = ScrollController();
  final TransformationController _transformCtrl = TransformationController();
  final ValueNotifier<bool> _isZoomed = ValueNotifier<bool>(false);

  final Map<int, GlobalKey> _visibleKeys = {};
  final Map<int, double> _measuredHeights = {};
  final Set<int> _inflightPrefetch = {};

  int _currentPage = 0;
  int _scrollDir = 1; // 1 = 向下浏览（正向）, -1 = 向上回翻
  double _lastScrollOffset = 0.0;
  double _viewportWidth = 0.0;
  double _viewportHeight = 0.0;
  double _dpr = 2.0;

  bool _programmaticScroll = false;
  DateTime _lastTrackTime = DateTime.fromMillisecondsSinceEpoch(0);
  Offset? _pointerDownPos;
  bool _pointerMoved = false;

  int? _savedMaxCacheBytes;
  int? _savedMaxCacheCount;

  @override
  void initState() {
    super.initState();
    _expandImageCache();
    _currentPage = widget.initialPage.clamp(
      0,
      math.max(0, widget.reader.pageCount - 1),
    );
    _transformCtrl.addListener(_onTransformChanged);
    _scrollCtrl.addListener(_onScroll);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (_currentPage > 0) scrollToPage(_currentPage, animate: false);
      _prewarmDirectional(_currentPage);
    });
  }

  void _expandImageCache() {
    final cache = PaintingBinding.instance.imageCache;
    _savedMaxCacheBytes = cache.maximumSizeBytes;
    _savedMaxCacheCount = cache.maximumSize;
    const targetBytes = 256 * 1024 * 1024;
    const targetCount = 120;
    if (cache.maximumSizeBytes < targetBytes) {
      cache.maximumSizeBytes = targetBytes;
    }
    if (cache.maximumSize < targetCount) {
      cache.maximumSize = targetCount;
    }
  }

  void _restoreImageCache() {
    final cache = PaintingBinding.instance.imageCache;
    if (_savedMaxCacheBytes != null) {
      cache.maximumSizeBytes = _savedMaxCacheBytes!;
    }
    if (_savedMaxCacheCount != null) {
      cache.maximumSize = _savedMaxCacheCount!;
    }
  }

  @override
  void didUpdateWidget(covariant NativeComicStripView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.reader.sourceKey != widget.reader.sourceKey) {
      _visibleKeys.clear();
      _measuredHeights.clear();
      _inflightPrefetch.clear();
      _scrollDir = 1;
      _lastScrollOffset = 0.0;
      _currentPage = widget.initialPage.clamp(
        0,
        math.max(0, widget.reader.pageCount - 1),
      );
      _transformCtrl.value = Matrix4.identity();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          scrollToPage(_currentPage, animate: false);
          _prewarmDirectional(_currentPage);
        }
      });
    }
  }

  @override
  void dispose() {
    _restoreImageCache();
    _transformCtrl.removeListener(_onTransformChanged);
    _transformCtrl.dispose();
    _scrollCtrl.removeListener(_onScroll);
    _scrollCtrl.dispose();
    _isZoomed.dispose();
    super.dispose();
  }

  void _onTransformChanged() {
    final scale = _transformCtrl.value.getMaxScaleOnAxis();
    final zoomed = scale > 1.02;
    if (_isZoomed.value != zoomed) {
      _isZoomed.value = zoomed;
    }
  }

  int _computeDecodeWidth({required bool zoomed}) {
    final w = _viewportWidth > 0 ? _viewportWidth : 400.0;
    final scale = zoomed ? 1.6 : 1.0;
    return (w * _dpr * scale).round().clamp(720, zoomed ? 2048 : 1440);
  }

  double _estimatedPageHeight(double viewportWidth, int index) {
    final measured = _measuredHeights[index];
    if (measured != null && measured > 0) return measured;
    final ratio = widget.reader.pageRatios[index] ?? 0.707;
    return viewportWidth / ratio;
  }

  void scrollToPage(int page, {bool animate = false}) {
    final count = widget.reader.pageCount;
    if (count <= 0 || !_scrollCtrl.hasClients) return;
    final target = page.clamp(0, count - 1);
    _currentPage = target;

    final ctx = _visibleKeys[target]?.currentContext;
    if (ctx != null) {
      _programmaticScroll = true;
      Scrollable.ensureVisible(
        ctx,
        duration: animate ? const Duration(milliseconds: 160) : Duration.zero,
        alignment: 0.0,
      ).whenComplete(() {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          _programmaticScroll = false;
          _prewarmDirectional(target);
        });
      });
      return;
    }

    final viewportWidth = _viewportWidth > 0
        ? _viewportWidth
        : MediaQuery.of(context).size.width;
    final div = widget.settings.verticalDividerPx.toDouble();
    double targetOffset = 0.0;
    for (int i = 0; i < target; i++) {
      targetOffset += _estimatedPageHeight(viewportWidth, i) + div;
    }
    final maxExt = _scrollCtrl.position.maxScrollExtent;
    final clamped = targetOffset.clamp(0.0, maxExt > 0 ? maxExt : targetOffset);

    _programmaticScroll = true;
    if (animate) {
      _scrollCtrl
          .animateTo(
            clamped,
            duration: const Duration(milliseconds: 180),
            curve: Curves.easeOutCubic,
          )
          .whenComplete(() {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          _programmaticScroll = false;
          _prewarmDirectional(target);
        });
      });
    } else {
      _scrollCtrl.jumpTo(clamped);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _programmaticScroll = false;
        _prewarmDirectional(target);
      });
    }
  }

  void _onScroll() {
    if (_programmaticScroll || widget.reader.pageCount == 0) return;
    if (_scrollCtrl.hasClients) {
      final offset = _scrollCtrl.offset;
      final delta = offset - _lastScrollOffset;
      if (delta.abs() > 6.0) {
        _scrollDir = delta >= 0 ? 1 : -1;
        _lastScrollOffset = offset;
      }
    }
    final now = DateTime.now();
    if (now.difference(_lastTrackTime).inMilliseconds < 64) return;
    _lastTrackTime = now;
    _updateVisibleCurrentPage();
  }

  void _pruneDetachedKeys() {
    if (_visibleKeys.length <= 28) return;
    _visibleKeys.removeWhere((idx, key) => key.currentContext == null);
  }

  void _updateVisibleCurrentPage() {
    if (!mounted) return;
    final vh = _viewportHeight > 0
        ? _viewportHeight
        : MediaQuery.of(context).size.height;
    final viewportCenter = vh * 0.45;
    int? bestPage;
    double bestDist = double.infinity;

    for (final entry in _visibleKeys.entries) {
      final ctx = entry.value.currentContext;
      if (ctx == null) continue;
      final box = ctx.findRenderObject() as RenderBox?;
      if (box == null || !box.hasSize) continue;
      _measuredHeights[entry.key] = box.size.height;
      final topY = box.localToGlobal(Offset.zero).dy;
      final bottomY = topY + box.size.height;
      if (bottomY >= 0 && topY <= vh) {
        final centerY = (topY + bottomY) * 0.5;
        final dist = (centerY - viewportCenter).abs();
        if (dist < bestDist) {
          bestDist = dist;
          bestPage = entry.key;
        }
      }
    }

    _pruneDetachedKeys();

    if (bestPage != null && bestPage != _currentPage) {
      _currentPage = bestPage;
      widget.onPageChanged(bestPage);
      _prewarmDirectional(bestPage);
    }
  }

  int _resolveTargetDecodeWidth(Uint8List bytes, int baseDecodeW) {
    int targetW = baseDecodeW;
    if (widget.settings.autoDownscale &&
        widget.settings.downscaleZeroReencodeNative) {
      final dims = ComicDownscaleService.probeImageDimensions(bytes);
      if (dims != null) {
        final shortEdge = math.min(dims.width, dims.height);
        if (shortEdge > widget.settings.downscaleShortEdge) {
          final dstW = math.max(
            1,
            (dims.width * widget.settings.downscaleShortEdge / shortEdge).round(),
          );
          targetW = math.min(targetW, dstW);
        }
      }
    }
    return targetW;
  }

  /// 方向感知预取 + GPU 纹理预解码：
  /// 正向（滑动方向）主动预取 6 页，反向保留 2 页；
  /// 已在内存缓存中的页直接 precacheImage 预解码到 ImageCache，未命中的页异步拉取后再预解码。
  void _prewarmDirectional(int center) {
    if (!mounted) return;
    final count = widget.reader.pageCount;
    if (count <= 0) return;

    final baseDecodeW = _computeDecodeWidth(zoomed: _isZoomed.value);
    const aheadCount = 6;
    const behindCount = 2;

    final order = <int>[];
    // 先排滑动方向前方页（距离由近到远）
    for (int step = 1; step <= aheadCount; step++) {
      final idx = center + step * _scrollDir;
      if (idx >= 0 && idx < count) order.add(idx);
    }
    // 再排反方向少量邻页
    for (int step = 1; step <= behindCount; step++) {
      final idx = center - step * _scrollDir;
      if (idx >= 0 && idx < count) order.add(idx);
    }

    for (final idx in order) {
      final cached = widget.reader.getCachedPageSync(idx);
      if (cached != null) {
        final targetW = _resolveTargetDecodeWidth(cached, baseDecodeW);
        final provider = ResizeImage.resizeIfNeeded(
          targetW,
          null,
          MemoryImage(cached),
        );
        unawaited(precacheImage(provider, context).catchError((_) {}));
        continue;
      }

      if (_inflightPrefetch.contains(idx) || _inflightPrefetch.length >= 6) {
        continue;
      }
      _inflightPrefetch.add(idx);
      unawaited(() async {
        try {
          final bytes = await widget.reader.getPage(
            idx,
            prefetchNeighbors: false,
          );
          if (bytes != null && mounted) {
            final targetW = _resolveTargetDecodeWidth(bytes, baseDecodeW);
            final provider = ResizeImage.resizeIfNeeded(
              targetW,
              null,
              MemoryImage(bytes),
            );
            await precacheImage(provider, context).catchError((_) {});
          }
        } catch (_) {
        } finally {
          _inflightPrefetch.remove(idx);
        }
      }());
    }
  }

  @override
  Widget build(BuildContext context) {
    final screenSize = MediaQuery.of(context).size;
    _viewportWidth = screenSize.width;
    _viewportHeight = screenSize.height;
    _dpr = MediaQuery.of(context).devicePixelRatio;
    final count = widget.reader.pageCount;

    return Listener(
      onPointerDown: (e) {
        _pointerDownPos = e.position;
        _pointerMoved = false;
      },
      onPointerMove: (e) {
        final down = _pointerDownPos;
        if (down != null && (e.position - down).distance > 8.0) {
          _pointerMoved = true;
        }
      },
      onPointerUp: (e) {
        if (!_pointerMoved) {
          widget.onTap(e.position, screenSize);
        }
      },
      child: ValueListenableBuilder<bool>(
        valueListenable: _isZoomed,
        builder: (context, zoomed, _) {
          final safeDecodeWidth = _computeDecodeWidth(zoomed: zoomed);
          return InteractiveViewer(
            transformationController: _transformCtrl,
            minScale: 1.0,
            maxScale: 4.0,
            panEnabled: zoomed,
            scaleEnabled: true,
            child: NotificationListener<ScrollEndNotification>(
              onNotification: (_) {
                _updateVisibleCurrentPage();
                _prewarmDirectional(_currentPage);
                return false;
              },
              child: CustomScrollView(
                key: PageStorageKey<String>('native_strip_${widget.reader.sourceKey}'),
                controller: _scrollCtrl,
                cacheExtent: screenSize.height * 4.5,
                physics: zoomed
                    ? const NeverScrollableScrollPhysics()
                    : const ClampingScrollPhysics(),
                slivers: [
                  SliverList(
                    delegate: SliverChildBuilderDelegate(
                      (ctx, i) {
                        final key = _visibleKeys.putIfAbsent(i, () => GlobalKey());
                        return RepaintBoundary(
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              KeyedSubtree(
                                key: key,
                                child: StreamingComicPage(
                                  reader: widget.reader,
                                  pageIndex: i,
                                  fit: BoxFit.fitWidth,
                                  filterQuality:
                                      widget.settings.scaleAlgorithm.filterQuality,
                                  settings: widget.settings,
                                  decodeWidth: safeDecodeWidth,
                                ),
                              ),
                              if (i < count - 1 &&
                                  widget.settings.verticalDividerPx > 0)
                                Container(
                                  height:
                                      widget.settings.verticalDividerPx.toDouble(),
                                  color: Colors.black,
                                ),
                            ],
                          ),
                        );
                      },
                      childCount: count,
                      addAutomaticKeepAlives: false,
                      addRepaintBoundaries: false,
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }
}
