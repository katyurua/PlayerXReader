import 'dart:async';
import 'dart:isolate';
import 'dart:typed_data';
import 'dart:ui' as ui;
import 'package:flutter/material.dart';
import 'package:image/image.dart' as img;
import 'package:flutter/services.dart';
import '../services/app_database.dart';
import '../models/browser_item.dart';
import '../models/comic_settings.dart';
import '../services/image_folder_reader.dart';
import '../services/streaming_zip_reader.dart';

enum ComicReadingMode { ltr, rtl, vertical }

class ComicReaderScreen extends StatefulWidget {
  final List<BrowserItem> comics;
  final int initialIndex;
  final bool isImageGallery;

  const ComicReaderScreen({
    super.key,
    required this.comics,
    required this.initialIndex,
    this.isImageGallery = false,
  });

  @override
  State<ComicReaderScreen> createState() => _ComicReaderScreenState();
}

class _ComicReaderScreenState extends State<ComicReaderScreen> {
  late int _comicIndex;
  ComicPageSource? _reader;
  bool _loading = true;
  String? _error;

  int _totalPages = 0;
  int _currentPage = 0;
  final ValueNotifier<int> _pageNotifier = ValueNotifier<int>(0);
  bool _showControls = true;
  ComicReadingMode _mode = ComicReadingMode.ltr;
  final Map<int, GlobalKey> _verticalPageKeys = {};
  bool _programmaticScroll = false;
  int _verticalAnchorPage = 0;
  final GlobalKey _verticalCenterKey = GlobalKey();
  ComicSettings _settings = const ComicSettings();

  bool _slideshowActive = false;
  Timer? _slideshowTimer;

  bool _isZoomed = false;
  bool _verticalScrolling = false;
  int _lastVerticalScrollMs = 0;
  Offset? _pointerDownPos;
  bool _pointerMovedTooMuch = false;
  final TransformationController _transformCtrl = TransformationController();
  PageController? _pageController;
  final ScrollController _scrollController = ScrollController();

  BrowserItem get _currentComic => widget.comics[_comicIndex];

  @override
  void initState() {
    super.initState();
    _comicIndex = widget.initialIndex;
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    _transformCtrl.addListener(() {
      final scale = _transformCtrl.value.getMaxScaleOnAxis();
      final zoomed = scale > 1.02;
      if (zoomed != _isZoomed && mounted) {
        setState(() => _isZoomed = zoomed);
      }
    });
    _initAndLoad();
  }

  Future<void> _initAndLoad() async {
    _settings = await ComicSettings.load();
    final savedModeName = await AppDatabase.instance.getKv('comic_reading_mode_v1');
    if (savedModeName != null) {
      for (final m in ComicReadingMode.values) {
        if (m.name == savedModeName) {
          _mode = m;
          break;
        }
      }
    }
    _scrollController.addListener(_onVerticalScroll);
    await _loadComic();
  }

  void _onVerticalScroll() {
    if (_programmaticScroll || _mode != ComicReadingMode.vertical || _totalPages == 0) {
      return;
    }
    final viewportCenter = MediaQuery.of(context).size.height / 2;
    int? bestPage;
    double bestDist = double.infinity;
    for (final entry in _verticalPageKeys.entries) {
      final ctx = entry.value.currentContext;
      if (ctx == null) continue;
      final box = ctx.findRenderObject() as RenderBox?;
      if (box == null || !box.hasSize) continue;
      final pos = box.localToGlobal(Offset.zero);
      final centerY = pos.dy + box.size.height / 2;
      final dist = (centerY - viewportCenter).abs();
      if (dist < bestDist) {
        bestDist = dist;
        bestPage = entry.key;
      }
    }
    if (bestPage != null && bestPage != _currentPage) {
      _currentPage = bestPage;
      _pageNotifier.value = bestPage;
      _savePage(bestPage);
    }
  }

  Future<void> _loadComic() async {
    _stopSlideshow();
    setState(() {
      _loading = true;
      _error = null;
      _totalPages = 0;
    });
    await _reader?.close();
    _reader = null;

    try {
      final ComicPageSource reader;
      final int savedPage;
      if (widget.isImageGallery) {
        reader = ImageFolderReader(widget.comics)
          ..prefetchCount = _settings.prefetchPages
          ..maxCacheBytes = _settings.cacheSizeMb * 1024 * 1024;
        savedPage = widget.initialIndex
            .clamp(0, reader.pageCount == 0 ? 0 : reader.pageCount - 1);
      } else {
        reader = await StreamingZipReader.open(_currentComic)
          ..prefetchCount = _settings.prefetchPages
          ..maxCacheBytes = _settings.cacheSizeMb * 1024 * 1024;
        final rawPage =
            await AppDatabase.instance.getComicPage(_currentComic.cacheKey);
        savedPage =
            rawPage.clamp(0, reader.pageCount == 0 ? 0 : reader.pageCount - 1);
      }

      if (!mounted) {
        await reader.close();
        return;
      }

      _pageController?.dispose();
      _pageController = PageController(initialPage: savedPage);

      // Pre-warm initial page and neighbors before rendering
      if (reader.pageCount > 0) {
        final initBytes = await reader.getPage(savedPage);
        if (initBytes != null && mounted) {
          await precacheImage(MemoryImage(initBytes), context).catchError((_) {});
        }
        if (savedPage > 0) await reader.getPage(savedPage - 1);
      }

      if (!mounted) {
        await reader.close();
        return;
      }
      setState(() {
        _reader = reader;
        _totalPages = reader.pageCount;
        _currentPage = savedPage;
        _pageNotifier.value = savedPage;
        _verticalAnchorPage = savedPage;
        _loading = false;
      });
    } catch (e) {
      if (mounted) {
        setState(() {
          _error = e.toString();
          _loading = false;
        });
      }
    }
  }

  Future<void> _savePage(int page) async {
    if (widget.isImageGallery) return;
    await AppDatabase.instance.saveComicPage(_currentComic.cacheKey, page);
  }

  void _precacheNeighbors(int page) {
    final reader = _reader;
    if (reader == null || !mounted) return;
    for (final idx in [page + 1, page + 2, page - 1]) {
      if (idx < 0 || idx >= _totalPages) continue;
      final cached = reader.getCachedPageSync(idx);
      if (cached != null) {
        unawaited(precacheImage(MemoryImage(cached), context).catchError((_) {}));
      } else {
        reader.getPage(idx, prefetchNeighbors: false).then((bytes) {
          if (bytes != null && mounted) {
            precacheImage(MemoryImage(bytes), context).catchError((_) {});
          }
        });
      }
    }
  }

  void _jumpToPage(int page) {
    if (_totalPages == 0) return;
    final target = page.clamp(0, _totalPages - 1);
    if (target == _currentPage && _mode != ComicReadingMode.vertical) return;
    _currentPage = target;
    _pageNotifier.value = target;
    _precacheNeighbors(target);
    if (_mode != ComicReadingMode.vertical) setState(() {});
    _savePage(target);
    if (_mode != ComicReadingMode.vertical &&
        _pageController != null &&
        _pageController!.hasClients) {
      _pageController!.jumpToPage(target);
    } else if (_mode == ComicReadingMode.vertical) {
      _programmaticScroll = true;
      setState(() {
        _verticalAnchorPage = target;
      });
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_scrollController.hasClients) {
          _scrollController.jumpTo(0.0);
        }
        _programmaticScroll = false;
      });
    }
  }

  void _nextPage() {
    if (_currentPage < _totalPages - 1) {
      _jumpToPage(_currentPage + 1);
    }
  }

  void _prevPage() {
    if (_currentPage > 0) {
      _jumpToPage(_currentPage - 1);
    }
  }

  void _toggleSlideshow() {
    if (_slideshowActive) {
      _stopSlideshow();
    } else {
      _startSlideshow();
    }
  }

  void _startSlideshow() {
    _slideshowTimer?.cancel();
    setState(() => _slideshowActive = true);
    _slideshowTimer = Timer.periodic(
      Duration(seconds: _settings.slideshowSeconds),
      (_) {
        if (!mounted) return;
        if (_currentPage < _totalPages - 1) {
          _jumpToPage(_currentPage + 1);
        } else {
          _stopSlideshow();
        }
      },
    );
  }

  void _stopSlideshow() {
    _slideshowTimer?.cancel();
    _slideshowTimer = null;
    if (mounted && _slideshowActive) {
      setState(() => _slideshowActive = false);
    }
  }

  void _handleTapUp(TapUpDetails details, Size size) {
    if (_isZoomed) return;
    if (_mode == ComicReadingMode.vertical) {
      final sinceScroll =
          DateTime.now().millisecondsSinceEpoch - _lastVerticalScrollMs;
      if (_verticalScrolling || _pointerMovedTooMuch || sinceScroll < 300) {
        return;
      }
      final ny = details.localPosition.dy / size.height;
      // 条漫模式下仅极上下边缘才触发翻页，避免与上下滑动冲突误触
      if (ny > 0.85) {
        _nextPage();
        return;
      }
      if (ny < 0.15) {
        _prevPage();
        return;
      }
      setState(() => _showControls = !_showControls);
      return;
    }

    final nx = details.localPosition.dx / size.width;
    final ny = details.localPosition.dy / size.height;

    // Center 30% zone (0.35..0.65 x 0.35..0.65) toggles menu
    if (nx >= 0.35 && nx <= 0.65 && ny >= 0.35 && ny <= 0.65) {
      setState(() => _showControls = !_showControls);
      return;
    }

    // Right 30% or Bottom 30% -> Next page
    if (nx > 0.70 || ny > 0.70) {
      _nextPage();
      return;
    }

    // Left 30% or Top 30% -> Previous page
    if (nx < 0.30 || ny < 0.30) {
      _prevPage();
      return;
    }

    setState(() => _showControls = !_showControls);
  }

  Future<void> _updateSettings(ComicSettings next) async {
    final restartSlide =
        _slideshowActive && next.slideshowSeconds != _settings.slideshowSeconds;
    if (_reader != null) {
      _reader!.prefetchCount = next.prefetchPages;
      _reader!.maxCacheBytes = next.cacheSizeMb * 1024 * 1024;
    }
    setState(() => _settings = next);
    await next.save();
    if (restartSlide) _startSlideshow();
  }

  void _showReaderSettingsSheet() {
    showModalBottomSheet(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheetState) => SafeArea(
          child: ListView(
            shrinkWrap: true,
            padding: const EdgeInsets.all(16),
            children: [
              Text('阅读器设置', style: Theme.of(context).textTheme.titleMedium),
              const SizedBox(height: 12),
              Text('缩放算法：${_settings.scaleAlgorithm.label}'),
              const SizedBox(height: 6),
              Wrap(
                spacing: 8,
                children: ComicScaleAlgorithm.values.map((alg) {
                  return ChoiceChip(
                    label: Text(alg.label),
                    selected: _settings.scaleAlgorithm == alg,
                    onSelected: (_) async {
                      await _updateSettings(_settings.copyWith(scaleAlgorithm: alg));
                      setSheetState(() {});
                    },
                  );
                }).toList(),
              ),
              const SizedBox(height: 16),
              Text('条漫黑线宽度：${_settings.verticalDividerPx} px'),
              Slider(
                value: _settings.verticalDividerPx.toDouble(),
                min: 1,
                max: 10,
                divisions: 9,
                label: '${_settings.verticalDividerPx} px',
                onChanged: (v) async {
                  await _updateSettings(
                    _settings.copyWith(verticalDividerPx: v.round()),
                  );
                  setSheetState(() {});
                },
              ),
              const SizedBox(height: 8),
              Text('幻灯片自动翻页间隔：${_settings.slideshowSeconds} 秒'),
              Slider(
                value: _settings.slideshowSeconds.toDouble(),
                min: 1,
                max: 60,
                divisions: 59,
                label: '${_settings.slideshowSeconds} 秒',
                onChanged: (v) async {
                  await _updateSettings(
                    _settings.copyWith(slideshowSeconds: v.round()),
                  );
                  setSheetState(() {});
                },
              ),
              const Divider(),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('锐化滤镜'),
                value: _settings.sharpenEnabled,
                onChanged: (v) async {
                  await _updateSettings(_settings.copyWith(sharpenEnabled: v));
                  setSheetState(() {});
                },
              ),
              if (_settings.sharpenEnabled) ...[
                Wrap(
                  spacing: 8,
                  children: ComicSharpenFilter.values.map((f) {
                    return ChoiceChip(
                      label: Text(f.label),
                      selected: _settings.sharpenFilter == f,
                      onSelected: (_) async {
                        await _updateSettings(
                            _settings.copyWith(sharpenFilter: f));
                        setSheetState(() {});
                      },
                    );
                  }).toList(),
                ),
                const SizedBox(height: 8),
                Text('锐化程度：${_settings.sharpenStrength.toStringAsFixed(1)}'),
                Slider(
                  value: _settings.sharpenStrength,
                  min: 0.1,
                  max: 2.0,
                  divisions: 19,
                  label: _settings.sharpenStrength.toStringAsFixed(1),
                  onChanged: (v) async {
                    await _updateSettings(
                        _settings.copyWith(sharpenStrength: v));
                    setSheetState(() {});
                  },
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  @override
  void dispose() {
    _slideshowTimer?.cancel();
    _pageNotifier.dispose();
    _transformCtrl.dispose();
    _pageController?.dispose();
    _scrollController.dispose();
    _reader?.close();
    PaintingBinding.instance.imageCache.clearLiveImages();
    if (PaintingBinding.instance.imageCache.currentSizeBytes > 32 * 1024 * 1024) {
      PaintingBinding.instance.imageCache.clear();
    }
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final screenSize = MediaQuery.of(context).size;
    return Scaffold(
      backgroundColor: Colors.black,
      body: Stack(
        fit: StackFit.expand,
        children: [
          if (_loading)
            const Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  CircularProgressIndicator(),
                  SizedBox(height: 12),
                  Text('正在读取漫画目录...', style: TextStyle(color: Colors.white70)),
                ],
              ),
            )
          else if (_error != null)
            Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(_error!, style: const TextStyle(color: Colors.redAccent)),
                  const SizedBox(height: 12),
                  FilledButton(onPressed: _loadComic, child: const Text('重试')),
                ],
              ),
            )
          else if (_totalPages == 0)
            const Center(
              child: Text('压缩包内未找到图片', style: TextStyle(color: Colors.white)),
            )
          else
            Builder(
              builder: (ctx) {
                final dpr = MediaQuery.of(ctx).devicePixelRatio;
                final safeDecodeWidth = (screenSize.width * dpr * (_isZoomed ? 1.8 : 1.25))
                    .round()
                    .clamp(720, 1800);
                return Listener(
                  onPointerDown: (e) {
                    _pointerDownPos = e.position;
                    _pointerMovedTooMuch = false;
                  },
                  onPointerMove: (e) {
                    final down = _pointerDownPos;
                    if (down != null && (e.position - down).distance > 8.0) {
                      _pointerMovedTooMuch = true;
                    }
                  },
                  child: GestureDetector(
                    behavior: HitTestBehavior.translucent,
                    onTapUp: (d) => _handleTapUp(d, screenSize),
                    child: InteractiveViewer(
                      transformationController: _transformCtrl,
                      minScale: 1.0,
                      maxScale: 4.0,
                      panEnabled: _isZoomed,
                      child: _mode == ComicReadingMode.vertical
                          ? NotificationListener<ScrollNotification>(
                              onNotification: (n) {
                                if (n is ScrollStartNotification ||
                                    n is ScrollUpdateNotification) {
                                  _verticalScrolling = true;
                                  _lastVerticalScrollMs =
                                      DateTime.now().millisecondsSinceEpoch;
                                } else if (n is ScrollEndNotification) {
                                  _verticalScrolling = false;
                                  _lastVerticalScrollMs =
                                      DateTime.now().millisecondsSinceEpoch;
                                }
                                return false;
                              },
                              child: CustomScrollView(
                                controller: _scrollController,
                                center: _verticalCenterKey,
                                cacheExtent: 800,
                                physics: _isZoomed
                                    ? const NeverScrollableScrollPhysics()
                                    : const AlwaysScrollableScrollPhysics(),
                                slivers: [
                                  if (_verticalAnchorPage > 0)
                                    SliverList(
                                      delegate: SliverChildBuilderDelegate(
                                        (ctx, idx) {
                                          final pageIdx =
                                              _verticalAnchorPage - 1 - idx;
                                          return Column(
                                            key: ValueKey(
                                                'vpage_${_reader!.sourceKey}_$pageIdx'),
                                            mainAxisSize: MainAxisSize.min,
                                            children: [
                                              KeyedSubtree(
                                                key: _verticalPageKeys
                                                    .putIfAbsent(pageIdx,
                                                        () => GlobalKey()),
                                                child: _StreamingComicPage(
                                                  reader: _reader!,
                                                  pageIndex: pageIdx,
                                                  fit: BoxFit.fitWidth,
                                                  filterQuality: _settings
                                                      .scaleAlgorithm
                                                      .filterQuality,
                                                  settings: _settings,
                                                  decodeWidth: safeDecodeWidth,
                                                ),
                                              ),
                                              Container(
                                                height: _settings
                                                    .verticalDividerPx
                                                    .toDouble(),
                                                color: Colors.black,
                                              ),
                                            ],
                                          );
                                        },
                                        childCount: _verticalAnchorPage,
                                      ),
                                    ),
                                  SliverList(
                                    key: _verticalCenterKey,
                                    delegate: SliverChildBuilderDelegate(
                                      (ctx, idx) {
                                        final pageIdx =
                                            _verticalAnchorPage + idx;
                                        return Column(
                                          key: ValueKey(
                                              'vpage_${_reader!.sourceKey}_$pageIdx'),
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            KeyedSubtree(
                                              key: _verticalPageKeys.putIfAbsent(
                                                  pageIdx, () => GlobalKey()),
                                              child: _StreamingComicPage(
                                                reader: _reader!,
                                                pageIndex: pageIdx,
                                                fit: BoxFit.fitWidth,
                                                filterQuality: _settings
                                                    .scaleAlgorithm
                                                    .filterQuality,
                                                settings: _settings,
                                                decodeWidth: safeDecodeWidth,
                                              ),
                                            ),
                                            if (pageIdx < _totalPages - 1)
                                              Container(
                                                height: _settings
                                                    .verticalDividerPx
                                                    .toDouble(),
                                                color: Colors.black,
                                              ),
                                          ],
                                        );
                                      },
                                      childCount:
                                          _totalPages - _verticalAnchorPage,
                                    ),
                                  ),
                                ],
                              ),
                            )
                          : PageView.builder(
                              controller: _pageController,
                              allowImplicitScrolling: true,
                              physics: _isZoomed
                                  ? const NeverScrollableScrollPhysics()
                                  : const PageScrollPhysics(),
                              reverse: _mode == ComicReadingMode.rtl,
                              itemCount: _totalPages,
                              onPageChanged: (i) {
                                _currentPage = i;
                                _pageNotifier.value = i;
                                _savePage(i);
                                _precacheNeighbors(i);
                              },
                              itemBuilder: (_, i) => Center(
                                child: _StreamingComicPage(
                                  reader: _reader!,
                                  pageIndex: i,
                                  fit: BoxFit.contain,
                                  filterQuality:
                                      _settings.scaleAlgorithm.filterQuality,
                                  settings: _settings,
                                  decodeWidth: safeDecodeWidth,
                                ),
                              ),
                            ),
                    ),
                  ),
                );
              },
            ),

          if (_showControls)
            SafeArea(
              child: Column(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Container(
                    color: Colors.black54,
                    child: Row(
                      children: [
                        IconButton(
                          icon: const Icon(Icons.arrow_back, color: Colors.white),
                          onPressed: () => Navigator.pop(context),
                        ),
                        Expanded(
                          child: Text(
                            widget.isImageGallery && _currentPage < widget.comics.length ? widget.comics[_currentPage].name : _currentComic.name,
                            style: const TextStyle(color: Colors.white, fontSize: 15),
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        IconButton(
                          icon: Icon(
                            _slideshowActive
                                ? Icons.pause_circle_outline
                                : Icons.play_circle_outline,
                            color: _slideshowActive
                                ? const Color(0xFF4F8EF7)
                                : Colors.white,
                          ),
                          tooltip: '幻灯片自动翻页',
                          onPressed: _toggleSlideshow,
                        ),
                        IconButton(
                          icon: const Icon(Icons.tune_rounded, color: Colors.white),
                          tooltip: '阅读器设置',
                          onPressed: _showReaderSettingsSheet,
                        ),
                        PopupMenuButton<ComicReadingMode>(
                          icon: const Icon(Icons.menu_book_rounded, color: Colors.white),
                          tooltip: '阅读模式',
                          onSelected: (m) async {
                            await AppDatabase.instance.setKv('comic_reading_mode_v1', m.name);
                            if (!mounted) return;
                            setState(() {
                              _mode = m;
                              if (m != ComicReadingMode.vertical) {
                                _pageController?.dispose();
                                _pageController =
                                    PageController(initialPage: _currentPage);
                              }
                            });
                            if (m == ComicReadingMode.vertical) {
                              _jumpToPage(_currentPage);
                            }
                          },
                          itemBuilder: (_) => const [
                            PopupMenuItem(
                              value: ComicReadingMode.ltr,
                              child: Text('从左到右翻页'),
                            ),
                            PopupMenuItem(
                              value: ComicReadingMode.rtl,
                              child: Text('从右到左 (日漫)'),
                            ),
                            PopupMenuItem(
                              value: ComicReadingMode.vertical,
                              child: Text('上下连续条漫'),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                  if (_totalPages > 0)
                    Container(
                      color: Colors.black54,
                      padding: const EdgeInsets.fromLTRB(16, 4, 16, 10),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          ValueListenableBuilder<int>(
                            valueListenable: _pageNotifier,
                            builder: (_, pageVal, __) => Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Row(
                                  children: [
                                    Text(
                                      '${pageVal + 1} / $_totalPages',
                                      style: const TextStyle(color: Colors.white),
                                    ),
                                    Expanded(
                                      child: Slider(
                                        value: pageVal
                                            .clamp(0, (_totalPages - 1).clamp(0, 999999))
                                            .toDouble(),
                                        min: 0,
                                        max: (_totalPages - 1)
                                            .clamp(1, 999999)
                                            .toDouble(),
                                        onChanged: (v) => _jumpToPage(v.round()),
                                      ),
                                    ),
                                  ],
                                ),
                                Row(
                                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                                  children: [
                                    TextButton.icon(
                                      onPressed: pageVal > 0 ? _prevPage : null,
                                      icon: const Icon(Icons.chevron_left, color: Colors.white),
                                      label: const Text('上一页', style: TextStyle(color: Colors.white)),
                                    ),
                                    TextButton.icon(
                                      onPressed: pageVal < _totalPages - 1 ? _nextPage : null,
                                      icon: const Icon(Icons.chevron_right, color: Colors.white),
                                      label: const Text('下一页', style: TextStyle(color: Colors.white)),
                                    ),
                                  ],
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

class _StreamingComicPage extends StatefulWidget {
  final ComicPageSource reader;
  final int pageIndex;
  final BoxFit fit;
  final FilterQuality filterQuality;
  final ComicSettings settings;
  final int? decodeWidth;

  const _StreamingComicPage({
    required this.reader,
    required this.pageIndex,
    required this.fit,
    required this.filterQuality,
    required this.settings,
    this.decodeWidth,
  });

  @override
  State<_StreamingComicPage> createState() => _StreamingComicPageState();
}

class _StreamingComicPageState extends State<_StreamingComicPage> {
  static final Map<String, double> _aspectRatios = {};
  static final Map<String, Uint8List> _sharpenCache = {};
  Uint8List? _syncBytes;
  Future<Uint8List?>? _future;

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
    _syncBytes = null;
    _future = _loadProcessed();
  }

  @override
  void didUpdateWidget(covariant _StreamingComicPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.reader != widget.reader ||
        oldWidget.pageIndex != widget.pageIndex ||
        oldWidget.settings.sharpenEnabled != widget.settings.sharpenEnabled ||
        oldWidget.settings.sharpenFilter != widget.settings.sharpenFilter ||
        oldWidget.settings.sharpenStrength != widget.settings.sharpenStrength) {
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
      } catch (_) {}
    }();
  }

  Future<Uint8List?> _loadProcessed() async {
    final raw = await widget.reader.getPage(widget.pageIndex);
    if (raw == null) return null;
    _recordRatio(raw);
    if (!widget.settings.sharpenEnabled) return raw;
    final kernel = widget.settings.sharpenFilter.kernel;
    final amount = widget.settings.sharpenStrength;
    final result = await Isolate.run(() {
      final decoded = img.decodeImage(raw);
      if (decoded == null) return raw;
      final out = img.convolution(decoded, filter: kernel, amount: amount);
      return Uint8List.fromList(img.encodeJpg(out, quality: 92));
    });
    if (_sharpenCache.length > 24) {
      _sharpenCache.remove(_sharpenCache.keys.first);
    }
    _sharpenCache[_sharpenKey] = result;
    return result;
  }

  Widget _buildPlaceholder() {
    final ratio = widget.reader.pageRatios[widget.pageIndex] ?? _aspectRatios[_ratioKey] ?? 0.707;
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

  @override
  Widget build(BuildContext context) {
    if (_syncBytes != null) {
      return Image.memory(
        _syncBytes!,
        fit: widget.fit,
        cacheWidth: widget.decodeWidth,
        filterQuality: widget.filterQuality,
        gaplessPlayback: true,
      );
    }
    return FutureBuilder<Uint8List?>(
      future: _future,
      builder: (context, snap) {
        final data = snap.data;
        if (data != null) {
          return Image.memory(
            data,
            fit: widget.fit,
            cacheWidth: widget.decodeWidth,
            filterQuality: widget.filterQuality,
            gaplessPlayback: true,
          );
        }
        return _buildPlaceholder();
      },
    );
  }
}
