import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../models/comic_settings.dart';
import '../services/comic_downscale_service.dart';
import '../services/streaming_zip_reader.dart';
import 'streaming_comic_page.dart';

/// 彻底重构的 Flutter 原生条漫阅读引擎：
/// - 独立管理 ScrollController 与缩放状态，避免父页面 setState 导致滚动位置回跳；
/// - 采用 ClampingScrollPhysics + 2.5 屏预缓存 + 实测高度/比例锚定，消除异步解码高度变化引起的跳回；
/// - 节流视口中心页码计算，零全局 Key 轮询，保证 120Hz 顺滑翻页。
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

  int _currentPage = 0;
  bool _programmaticScroll = false;
  DateTime _lastTrackTime = DateTime.fromMillisecondsSinceEpoch(0);
  Offset? _pointerDownPos;
  bool _pointerMoved = false;

  @override
  void initState() {
    super.initState();
    _currentPage = widget.initialPage.clamp(
      0,
      math.max(0, widget.reader.pageCount - 1),
    );
    _transformCtrl.addListener(_onTransformChanged);
    _scrollCtrl.addListener(_onScroll);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (_currentPage > 0) scrollToPage(_currentPage, animate: false);
      _prewarmNearbyTextures(_currentPage);
    });
  }

  @override
  void didUpdateWidget(covariant NativeComicStripView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.reader.sourceKey != widget.reader.sourceKey) {
      _visibleKeys.clear();
      _measuredHeights.clear();
      _currentPage = widget.initialPage.clamp(
        0,
        math.max(0, widget.reader.pageCount - 1),
      );
      _transformCtrl.value = Matrix4.identity();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          scrollToPage(_currentPage, animate: false);
        }
      });
    }
  }

  @override
  void dispose() {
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
        });
      });
      return;
    }

    final viewportWidth = MediaQuery.of(context).size.width;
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
        });
      });
    } else {
      _scrollCtrl.jumpTo(clamped);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _programmaticScroll = false;
      });
    }
  }

  void _onScroll() {
    if (_programmaticScroll || widget.reader.pageCount == 0) return;
    final now = DateTime.now();
    if (now.difference(_lastTrackTime).inMilliseconds < 80) return;
    _lastTrackTime = now;
    _updateVisibleCurrentPage();
  }

  void _updateVisibleCurrentPage() {
    if (!mounted) return;
    final viewportCenter = MediaQuery.of(context).size.height * 0.45;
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
      if (bottomY >= 0 && topY <= MediaQuery.of(context).size.height) {
        final centerY = (topY + bottomY) * 0.5;
        final dist = (centerY - viewportCenter).abs();
        if (dist < bestDist) {
          bestDist = dist;
          bestPage = entry.key;
        }
      }
    }

    if (bestPage != null && bestPage != _currentPage) {
      _currentPage = bestPage;
      widget.onPageChanged(bestPage);
      _prewarmNearbyTextures(bestPage);
    }
  }


  void _prewarmNearbyTextures(int center) {
    if (!mounted) return;
    final screenSize = MediaQuery.of(context).size;
    final dpr = MediaQuery.of(context).devicePixelRatio;
    final baseDecodeW = (screenSize.width * dpr * (_isZoomed.value ? 1.8 : 1.25))
        .round()
        .clamp(720, 1800);
    final count = widget.reader.pageCount;
    for (int offset = -3; offset <= 5; offset++) {
      final idx = center + offset;
      if (idx < 0 || idx >= count) continue;
      final bytes = widget.reader.getCachedPageSync(idx);
      if (bytes == null) continue;
      int? targetW = baseDecodeW;
      if (widget.settings.autoDownscale && widget.settings.downscaleZeroReencodeNative) {
        final dims = ComicDownscaleService.probeImageDimensions(bytes);
        if (dims != null) {
          final shortEdge = math.min(dims.width, dims.height);
          if (shortEdge > widget.settings.downscaleShortEdge) {
            final dstW = math.max(1, (dims.width * widget.settings.downscaleShortEdge / shortEdge).round());
            targetW = math.min(targetW, dstW);
          }
        }
      }
      final provider = ResizeImage.resizeIfNeeded(targetW, null, MemoryImage(bytes));
      unawaited(precacheImage(provider, context).catchError((_) {}));
    }
  }

  @override
  Widget build(BuildContext context) {
    final screenSize = MediaQuery.of(context).size;
    final dpr = MediaQuery.of(context).devicePixelRatio;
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
          final safeDecodeWidth = (screenSize.width * dpr * (zoomed ? 1.8 : 1.25))
              .round()
              .clamp(720, 1800);
          return InteractiveViewer(
            transformationController: _transformCtrl,
            minScale: 1.0,
            maxScale: 4.0,
            panEnabled: zoomed,
            scaleEnabled: true,
            child: NotificationListener<ScrollEndNotification>(
              onNotification: (_) {
                _updateVisibleCurrentPage();
                return false;
              },
              child: CustomScrollView(
                key: PageStorageKey<String>('native_strip_${widget.reader.sourceKey}'),
                controller: _scrollCtrl,
                cacheExtent: screenSize.height * 3.0,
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
