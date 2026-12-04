import 'dart:async';
import 'dart:collection';
import 'dart:isolate';
import 'dart:typed_data';
import 'dart:ui' as ui;
import 'package:flutter/material.dart';
import 'package:image/image.dart' as img;
import 'package:flutter/services.dart';
import '../services/app_database.dart';
import '../models/browser_item.dart';
import '../models/comic_settings.dart';
import '../services/comic_downscale_service.dart';
import '../services/image_folder_reader.dart';
import '../services/smb_stream_proxy.dart';
import '../services/streaming_zip_reader.dart';
import '../widgets/comic_downscale_debug_overlay.dart';
import '../widgets/web_comic_strip_view.dart';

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
  final GlobalKey<WebComicStripViewState> _webStripKey = GlobalKey<WebComicStripViewState>();
  String? _webSessionToken;
  String? _webViewUrl;
  ComicSettings _settings = const ComicSettings();
  int _bgDownscaleSession = 0;
  final Queue<int> _bgDownscaleQueue = Queue<int>();
  final Set<int> _bgDownscaleActive = {};
  final Set<int> _bgDownscaleDone = {};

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

  bool get _useWebViewStrip =>
      _mode == ComicReadingMode.vertical &&
      _settings.verticalEngine == ComicVerticalEngine.webview;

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
    ComicDownscaleService.instance.syncConfig(_settings);
    await _loadComic();
  }

  void _onVerticalScroll() {
    if (_programmaticScroll ||
        _mode != ComicReadingMode.vertical ||
        _useWebViewStrip ||
        _totalPages == 0) {
      return;
    }
    _verticalScrolling = true;
    _lastVerticalScrollMs = DateTime.now().millisecondsSinceEpoch;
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
      if (_settings.autoDownscale) _scheduleFullDownscale(bestPage);
    }
  }

  void _teardownWebSession() {
    if (_webSessionToken != null) {
      SmbStreamProxy.instance.unregisterComicSource(_webSessionToken!);
      _webSessionToken = null;
    }
    _webViewUrl = null;
  }

  void _stopBackgroundDownscale() {
    _bgDownscaleSession++;
    _bgDownscaleQueue.clear();
    _bgDownscaleActive.clear();
    _bgDownscaleDone.clear();
  }

  /// 生成 2:1 双向优先队列：如 anchor=33 -> 33,34,35,32,36,37,31,38,39,30,40,41...
  List<int> _buildDownscalePriorityOrder(int anchor, int totalPages) {
    final order = <int>[];
    if (totalPages <= 0) return order;
    final a = anchor.clamp(0, totalPages - 1);
    order.add(a);
    int fwd = 1;
    int bwd = 1;
    while (a + fwd < totalPages || a - bwd >= 0) {
      for (int k = 0; k < 2; k++) {
        if (a + fwd < totalPages) order.add(a + fwd);
        fwd++;
      }
      if (a - bwd >= 0) order.add(a - bwd);
      bwd++;
    }
    return order;
  }

  /// 开启自动 Downscale 时后台全量预转换：
  /// 翻页时立刻清空等待队列，不打断正在处理中的任务，并跳过正在处理或已完成的页。
  void _scheduleFullDownscale(int anchorPage) {
    final reader = _reader;
    if (!mounted ||
        reader == null ||
        !_settings.autoDownscale ||
        _totalPages <= 0) {
      return;
    }
    final sid = _bgDownscaleSession;
    _bgDownscaleQueue.clear();
    final order = _buildDownscalePriorityOrder(anchorPage, _totalPages);
    for (final idx in order) {
      if (_bgDownscaleActive.contains(idx) || _bgDownscaleDone.contains(idx)) {
        continue;
      }
      if (reader.getCachedPageSync(idx) != null) {
        _bgDownscaleDone.add(idx);
        continue;
      }
      _bgDownscaleQueue.addLast(idx);
    }

    final maxWorkers = _settings.downscaleConcurrency.clamp(1, 6);
    while (_bgDownscaleActive.length < maxWorkers &&
        _bgDownscaleQueue.isNotEmpty) {
      _launchNextDownscaleTask(sid);
    }
  }

  void _launchNextDownscaleTask(int sid) {
    if (!mounted ||
        sid != _bgDownscaleSession ||
        !_settings.autoDownscale ||
        _bgDownscaleQueue.isEmpty) {
      return;
    }
    final reader = _reader;
    if (reader == null) return;
    final idx = _bgDownscaleQueue.removeFirst();
    if (_bgDownscaleActive.contains(idx) || _bgDownscaleDone.contains(idx)) {
      if (_bgDownscaleQueue.isNotEmpty) {
        _launchNextDownscaleTask(sid);
      }
      return;
    }

    _bgDownscaleActive.add(idx);
    reader.getPageResult(idx, prefetchNeighbors: false).then((res) {
      _bgDownscaleActive.remove(idx);
      if (sid == _bgDownscaleSession && res.bytes != null) {
        _bgDownscaleDone.add(idx);
      }
      if (!mounted ||
          sid != _bgDownscaleSession ||
          !_settings.autoDownscale) {
        return;
      }
      final maxWorkers = _settings.downscaleConcurrency.clamp(1, 6);
      while (_bgDownscaleActive.length < maxWorkers &&
          _bgDownscaleQueue.isNotEmpty) {
        _launchNextDownscaleTask(sid);
      }
    }).catchError((_) {
      _bgDownscaleActive.remove(idx);
      if (mounted &&
          sid == _bgDownscaleSession &&
          _settings.autoDownscale &&
          _bgDownscaleQueue.isNotEmpty) {
        _launchNextDownscaleTask(sid);
      }
    });
  }

  Future<void> _loadComic() async {
    _stopSlideshow();
    _stopBackgroundDownscale();
    ComicDownscaleService.instance.resetStats();
    ComicDownscaleService.instance.syncConfig(_settings);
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
          ..applySettings(_settings);
        savedPage = widget.initialIndex
            .clamp(0, reader.pageCount == 0 ? 0 : reader.pageCount - 1);
      } else {
        reader = await StreamingZipReader.open(_currentComic)
          ..applySettings(_settings);
        final rawPage = _settings.rememberComicPosition
            ? await AppDatabase.instance.getComicPage(_currentComic.cacheKey)
            : 0;
        savedPage =
            rawPage.clamp(0, reader.pageCount == 0 ? 0 : reader.pageCount - 1);
      }

      if (!mounted) {
        await reader.close();
        return;
      }

      _pageController?.dispose();
      _pageController = PageController(initialPage: savedPage);

      // 原生模式在加载时预热首图；WebView 条漫模式交由 WebView 映射本地 HTTP 地址按需加载
      if (!_useWebViewStrip && reader.pageCount > 0) {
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
      _teardownWebSession();
      String? token;
      String? webUrl;
      if (_useWebViewStrip) {
        token = '${DateTime.now().microsecondsSinceEpoch}_${reader.sourceKey.hashCode}';
        SmbStreamProxy.instance.registerComicSource(token, reader);
        webUrl = SmbStreamProxy.instance.buildComicViewUrl(
          token: token,
          startPage: savedPage,
          dividerPx: _settings.verticalDividerPx,
        );
      }
      setState(() {
        _reader = reader;
        _webSessionToken = token;
        _webViewUrl = webUrl;
        _totalPages = reader.pageCount;
        _currentPage = savedPage;
        _pageNotifier.value = savedPage;
        _verticalAnchorPage = savedPage;
        _loading = false;
      });
      await _savePage(savedPage);
      if (_settings.autoDownscale) {
        _scheduleFullDownscale(savedPage);
      }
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
    await AppDatabase.instance.saveComicPage(
      _currentComic.cacheKey,
      page,
      totalPages: _totalPages,
    );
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
    if (!_useWebViewStrip) setState(() {});
    _savePage(target);
    if (_settings.autoDownscale) _scheduleFullDownscale(target);
    if (_mode != ComicReadingMode.vertical &&
        _pageController != null &&
        _pageController!.hasClients) {
      _pageController!.jumpToPage(target);
    } else if (_useWebViewStrip) {
      _webStripKey.currentState?.scrollToPage(target);
    } else if (_mode == ComicReadingMode.vertical) {
      final ctx = _verticalPageKeys[target]?.currentContext;
      if (ctx != null) {
        _programmaticScroll = true;
        Scrollable.ensureVisible(
          ctx,
          duration: const Duration(milliseconds: 120),
          alignment: 0.0,
        ).whenComplete(() => _programmaticScroll = false);
      } else if (_scrollController.hasClients && _totalPages > 1) {
        final maxExt = _scrollController.position.maxScrollExtent;
        if (maxExt > 0) {
          _programmaticScroll = true;
          _scrollController.jumpTo(
            (maxExt * target / (_totalPages - 1)).clamp(0.0, maxExt),
          );
          _programmaticScroll = false;
        }
      }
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

  void _ensureWebSessionForPage(int startPage) {
    final reader = _reader;
    if (reader == null) return;
    _teardownWebSession();
    final token =
        '${DateTime.now().microsecondsSinceEpoch}_${reader.sourceKey.hashCode}';
    SmbStreamProxy.instance.registerComicSource(token, reader);
    _webSessionToken = token;
    _webViewUrl = SmbStreamProxy.instance.buildComicViewUrl(
      token: token,
      startPage: startPage,
      dividerPx: _settings.verticalDividerPx,
    );
  }

  Future<void> _updateSettings(ComicSettings next) async {
    final restartSlide =
        _slideshowActive && next.slideshowSeconds != _settings.slideshowSeconds;
    final engineChanged = next.verticalEngine != _settings.verticalEngine;
    final dsChanged = next.autoDownscale != _settings.autoDownscale ||
        next.downscaleShortEdge != _settings.downscaleShortEdge ||
        next.downscaleAlgorithm != _settings.downscaleAlgorithm ||
        next.downscaleFormat != _settings.downscaleFormat ||
        next.downscaleQuality != _settings.downscaleQuality;
    ComicDownscaleService.instance.syncConfig(next);
    if (_reader != null) {
      _reader!.applySettings(next);
    }
    _settings = next;
    if (engineChanged && _mode == ComicReadingMode.vertical) {
      _transformCtrl.value = Matrix4.identity();
      _isZoomed = false;
      if (next.verticalEngine == ComicVerticalEngine.webview) {
        _ensureWebSessionForPage(_currentPage);
      } else {
        _teardownWebSession();
      }
    }
    setState(() {});
    if (dsChanged) {
      _stopBackgroundDownscale();
      if (next.autoDownscale) {
        _scheduleFullDownscale(_currentPage);
      }
    }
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
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('自动从上次位置继续阅读'),
                subtitle: const Text('关闭时每次打开均从第 1 页开始'),
                value: _settings.rememberComicPosition,
                onChanged: (v) async {
                  await _updateSettings(
                      _settings.copyWith(rememberComicPosition: v));
                  setSheetState(() {});
                },
              ),
              Text('条漫渲染模式：${_settings.verticalEngine.label}'),
              const SizedBox(height: 6),
              Wrap(
                spacing: 8,
                children: ComicVerticalEngine.values.map((eng) {
                  return ChoiceChip(
                    label: Text(eng.label),
                    selected: _settings.verticalEngine == eng,
                    onSelected: (_) async {
                      await _updateSettings(
                          _settings.copyWith(verticalEngine: eng));
                      setSheetState(() {});
                    },
                  );
                }).toList(),
              ),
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
              const Divider(),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('自动 Downscale 缩小大图'),
                subtitle: const Text('原始图像短边超过阈值时自动缩小后再渲染'),
                value: _settings.autoDownscale,
                onChanged: (v) async {
                  await _updateSettings(_settings.copyWith(autoDownscale: v));
                  setSheetState(() {});
                },
              ),
              if (_settings.autoDownscale) ...[
                Text('目标分辨率（以短边计）：${_settings.downscaleShortEdge}p'),
                const SizedBox(height: 6),
                Wrap(
                  spacing: 8,
                  children: ComicSettings.downscaleShortEdgeOptions.map((px) {
                    return ChoiceChip(
                      label: Text('${px}p'),
                      selected: _settings.downscaleShortEdge == px,
                      onSelected: (_) async {
                        await _updateSettings(
                            _settings.copyWith(downscaleShortEdge: px));
                        setSheetState(() {});
                      },
                    );
                  }).toList(),
                ),
                const SizedBox(height: 10),
                Text('Downscale 算法：${_settings.downscaleAlgorithm.label}'),
                const SizedBox(height: 6),
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  children: ComicDownscaleAlgorithm.values.map((alg) {
                    return ChoiceChip(
                      label: Text(alg.label),
                      selected: _settings.downscaleAlgorithm == alg,
                      onSelected: (_) async {
                        await _updateSettings(
                            _settings.copyWith(downscaleAlgorithm: alg));
                        setSheetState(() {});
                      },
                    );
                  }).toList(),
                ),
                const SizedBox(height: 10),
                Text('输出格式：${_settings.downscaleFormat.label}'),
                const SizedBox(height: 6),
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  children: ComicDownscaleFormat.values.map((fmt) {
                    return ChoiceChip(
                      label: Text(fmt.name.toUpperCase()),
                      selected: _settings.downscaleFormat == fmt,
                      onSelected: (_) async {
                        await _updateSettings(
                            _settings.copyWith(downscaleFormat: fmt));
                        setSheetState(() {});
                      },
                    );
                  }).toList(),
                ),
                const SizedBox(height: 10),
                Text(
                  _settings.downscaleFormat == ComicDownscaleFormat.png
                      ? 'JPEG 输出画质：${_settings.downscaleQuality}（当前为 PNG 无损模式，暂不生效）'
                      : 'JPEG 输出画质：${_settings.downscaleQuality}',
                ),
                Slider(
                  value: _settings.downscaleQuality.toDouble(),
                  min: 30,
                  max: 100,
                  divisions: 14,
                  label: '${_settings.downscaleQuality}',
                  onChanged: (v) async {
                    await _updateSettings(
                        _settings.copyWith(downscaleQuality: v.round()));
                    setSheetState(() {});
                  },
                ),
                const SizedBox(height: 4),
                Text('并行处理任务数：${_settings.downscaleConcurrency} 路'),
                Slider(
                  value: _settings.downscaleConcurrency.toDouble(),
                  min: 1,
                  max: 6,
                  divisions: 5,
                  label: '${_settings.downscaleConcurrency} 路',
                  onChanged: (v) async {
                    await _updateSettings(
                        _settings.copyWith(downscaleConcurrency: v.round()));
                    setSheetState(() {});
                  },
                ),
              ],
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('Downscale 调试悬浮层'),
                subtitle: const Text('显示实时缩小性能、体积统计与处理日志'),
                value: _settings.downscaleDebug,
                onChanged: (v) async {
                  await _updateSettings(_settings.copyWith(downscaleDebug: v));
                  setSheetState(() {});
                },
              ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  void dispose() {
    _stopBackgroundDownscale();
    _slideshowTimer?.cancel();
    _pageNotifier.dispose();
    _transformCtrl.dispose();
    _pageController?.dispose();
    _scrollController.dispose();
    if (_webSessionToken != null) {
      SmbStreamProxy.instance.unregisterComicSource(_webSessionToken!);
    }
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
                if (_useWebViewStrip) {
                  return _webViewUrl == null
                      ? const SizedBox.shrink()
                      : WebComicStripView(
                          key: _webStripKey,
                          url: _webViewUrl!,
                          onPageChanged: (page) {
                            if (!mounted || page == _currentPage) return;
                            _currentPage = page;
                            _pageNotifier.value = page;
                            _savePage(page);
                            if (widget.isImageGallery) {
                              setState(() {});
                            }
                          },
                          onTapVerticalFraction: (ny) {
                            if (!mounted) return;
                            if (ny > 0.85) {
                              _nextPage();
                            } else if (ny < 0.15) {
                              _prevPage();
                            } else {
                              setState(() => _showControls = !_showControls);
                            }
                          },
                        );
                }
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
                      child: KeyedSubtree(
                        key: ValueKey('page_mode_${_mode.name}_${_settings.verticalEngine.name}_$_comicIndex'),
                        child: SizedBox.expand(
                          child: _mode == ComicReadingMode.vertical
                              ? NotificationListener<ScrollNotification>(
                                  onNotification: (n) {
                                    if (n is ScrollEndNotification) {
                                      _verticalScrolling = false;
                                    }
                                    return false;
                                  },
                                  child: ListView.separated(
                                    controller: _scrollController,
                                    physics: _isZoomed
                                        ? const NeverScrollableScrollPhysics()
                                        : const BouncingScrollPhysics(),
                                    itemCount: _totalPages,
                                    separatorBuilder: (_, __) => Container(
                                      height: _settings.verticalDividerPx.toDouble(),
                                      color: Colors.black,
                                    ),
                                    itemBuilder: (_, i) {
                                      final key = _verticalPageKeys.putIfAbsent(
                                        i,
                                        () => GlobalKey(),
                                      );
                                      return KeyedSubtree(
                                        key: key,
                                        child: _StreamingComicPage(
                                          reader: _reader!,
                                          pageIndex: i,
                                          fit: BoxFit.fitWidth,
                                          filterQuality: _settings.scaleAlgorithm.filterQuality,
                                          settings: _settings,
                                          decodeWidth: safeDecodeWidth,
                                        ),
                                      );
                                    },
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
                                if (_settings.autoDownscale) _scheduleFullDownscale(i);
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
                    ),
                  ),
                );
              },
            ),

          if (_settings.downscaleDebug)
            const ComicDownscaleDebugOverlay(),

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
                            _transformCtrl.value = Matrix4.identity();
                            _isZoomed = false;
                            if (m == ComicReadingMode.vertical) {
                              if (_settings.verticalEngine ==
                                  ComicVerticalEngine.webview) {
                                _ensureWebSessionForPage(_currentPage);
                              } else {
                                _teardownWebSession();
                              }
                              setState(() => _mode = m);
                            } else {
                              _teardownWebSession();
                              setState(() {
                                _mode = m;
                                _pageController?.dispose();
                                _pageController =
                                    PageController(initialPage: _currentPage);
                              });
                              _precacheNeighbors(_currentPage);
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
  Future<({Uint8List? bytes, String? error})>? _future;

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
    final res = await widget.reader.getPageResult(widget.pageIndex);
    final raw = res.bytes;
    if (raw == null) return (bytes: null, error: res.error ?? '图片加载失败');
    _recordRatio(raw);
    if (!widget.settings.sharpenEnabled) return (bytes: raw, error: null);
    final kernel = widget.settings.sharpenFilter.kernel;
    final amount = widget.settings.sharpenStrength;
    final result = await _sharpenInIsolate(raw, kernel, amount);
    if (_sharpenCache.length > 24) {
      _sharpenCache.remove(_sharpenCache.keys.first);
    }
    _sharpenCache[_sharpenKey] = result;
    return (bytes: result, error: null);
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

  Widget _buildErrorBox(String reason) {
    return Padding(
      padding: const EdgeInsets.all(24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Icon(Icons.broken_image_outlined, color: Colors.redAccent, size: 42),
          const SizedBox(height: 10),
          Text(
            '第 ${widget.pageIndex + 1} 页加载失败\n$reason',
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
            label: const Text('重试'),
          ),
        ],
      ),
    );
  }

  Widget _buildMemoryImage(Uint8List bytes) {
    return Image.memory(
      bytes,
      fit: widget.fit,
      cacheWidth: widget.decodeWidth,
      filterQuality: widget.filterQuality,
      gaplessPlayback: true,
      errorBuilder: (_, error, __) => _buildErrorBox('图片解码失败: $error'),
    );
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
          res?.error ?? (snap.error?.toString() ?? '图片加载失败'),
        );
      },
    );
  }
}
