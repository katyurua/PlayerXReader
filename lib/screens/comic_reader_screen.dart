import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../services/app_database.dart';
import '../l10n/l10n_ext.dart';
import '../models/browser_item.dart';
import '../models/comic_settings.dart';
import '../services/comic_downscale_scheduler.dart';
import '../services/comic_downscale_service.dart';
import '../services/image_folder_reader.dart';
import '../services/smb_stream_proxy.dart';
import '../services/streaming_zip_reader.dart';
import '../widgets/comic_downscale_debug_overlay.dart';
import '../widgets/streaming_comic_page.dart';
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
  final GlobalKey<WebComicStripViewState> _webStripKey = GlobalKey<WebComicStripViewState>();
  String? _webSessionToken;
  String? _webViewUrl;
  ComicSettings _settings = const ComicSettings();
  final ComicDownscaleScheduler _downscaleScheduler = ComicDownscaleScheduler();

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

  void _stopBackgroundDownscale() => _downscaleScheduler.stop();

  void _scheduleFullDownscale(int anchorPage) {
    _downscaleScheduler.schedule(
      reader: _reader,
      settings: _settings,
      anchorPage: anchorPage,
      totalPages: _totalPages,
      isActive: () => mounted,
    );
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
        next.downscaleQuality != _settings.downscaleQuality ||
        next.downscaleNativeEngine != _settings.downscaleNativeEngine ||
        next.downscaleZeroReencodeNative != _settings.downscaleZeroReencodeNative;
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
              Text(context.l10n.readerSettingsTitle, style: Theme.of(context).textTheme.titleMedium),
              const SizedBox(height: 12),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(context.l10n.rememberComicPosTitle),
                subtitle: Text(context.l10n.rememberComicPosSub),
                value: _settings.rememberComicPosition,
                onChanged: (v) async {
                  await _updateSettings(
                      _settings.copyWith(rememberComicPosition: v));
                  setSheetState(() {});
                },
              ),
              Text('${context.l10n.verticalEngineTitle}: ${_settings.verticalEngine.l10nLabel(context.l10n)}'),
              const SizedBox(height: 6),
              Wrap(
                spacing: 8,
                children: ComicVerticalEngine.values.map((eng) {
                  return ChoiceChip(
                    label: Text(eng.l10nLabel(context.l10n)),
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
              Text(context.l10n.scaleAlgoLabel(_settings.scaleAlgorithm.label)),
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
              Text(context.l10n.verticalDividerLabel(_settings.verticalDividerPx)),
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
              Text(context.l10n.slideshowIntervalLabel(_settings.slideshowSeconds)),
              Slider(
                value: _settings.slideshowSeconds.toDouble(),
                min: 1,
                max: 60,
                divisions: 59,
                label: context.l10n.unitSec(_settings.slideshowSeconds),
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
                title: Text(context.l10n.sharpenFilterTitle),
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
                      label: Text(f.l10nLabel(context.l10n)),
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
                Text(context.l10n.sharpenStrengthLabel(_settings.sharpenStrength.toStringAsFixed(1))),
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
                title: Text(context.l10n.autoDownscaleTitle),
                subtitle: Text(context.l10n.autoDownscaleSub),
                value: _settings.autoDownscale,
                onChanged: (v) async {
                  await _updateSettings(_settings.copyWith(autoDownscale: v));
                  setSheetState(() {});
                },
              ),
              if (_settings.autoDownscale) ...[
                Text('${context.l10n.downscaleTargetRes}: ${_settings.downscaleShortEdge}p'),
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
                Text('${context.l10n.downscaleAlgoTitle}: ${_settings.downscaleAlgorithm.l10nLabel(context.l10n)}'),
                const SizedBox(height: 6),
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  children: ComicDownscaleAlgorithm.values.map((alg) {
                    return ChoiceChip(
                      label: Text(alg.l10nLabel(context.l10n)),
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
                Text('${context.l10n.downscaleFormatTitle}: ${_settings.downscaleFormat.l10nLabel(context.l10n)}'),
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
                      ? context.l10n.downscaleQualityPngHint(_settings.downscaleQuality)
                      : context.l10n.downscaleQualityLabel(_settings.downscaleQuality),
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
                Text(context.l10n.downscaleConcurrencyLabel(_settings.downscaleConcurrency)),
                Slider(
                  value: _settings.downscaleConcurrency.toDouble(),
                  min: 1,
                  max: 6,
                  divisions: 5,
                  label: context.l10n.unitWorkers(_settings.downscaleConcurrency),
                  onChanged: (v) async {
                    await _updateSettings(
                        _settings.copyWith(downscaleConcurrency: v.round()));
                    setSheetState(() {});
                  },
                ),
              ],
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(context.l10n.downscaleDebugTitle),
                subtitle: Text(context.l10n.downscaleDebugSub),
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
            Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const CircularProgressIndicator(),
                  SizedBox(height: 12),
                  Text(context.l10n.loadingComicDir, style: const TextStyle(color: Colors.white70)),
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
                  FilledButton(onPressed: _loadComic, child: Text(context.l10n.retry)),
                ],
              ),
            )
          else if (_totalPages == 0)
            Center(
              child: Text(context.l10n.noImagesInArchive, style: const TextStyle(color: Colors.white)),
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
                                        child: StreamingComicPage(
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
                                child: StreamingComicPage(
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
                          tooltip: context.l10n.slideshowTooltip,
                          onPressed: _toggleSlideshow,
                        ),
                        IconButton(
                          icon: const Icon(Icons.tune_rounded, color: Colors.white),
                          tooltip: context.l10n.readerSettingsTooltip,
                          onPressed: _showReaderSettingsSheet,
                        ),
                        PopupMenuButton<ComicReadingMode>(
                          icon: const Icon(Icons.menu_book_rounded, color: Colors.white),
                          tooltip: context.l10n.readingModeTooltip,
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
                          itemBuilder: (_) => [
                            PopupMenuItem(
                              value: ComicReadingMode.ltr,
                              child: Text(context.l10n.modeLtr),
                            ),
                            PopupMenuItem(
                              value: ComicReadingMode.rtl,
                              child: Text(context.l10n.modeRtl),
                            ),
                            PopupMenuItem(
                              value: ComicReadingMode.vertical,
                              child: Text(context.l10n.modeVertical),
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
                                      label: Text(context.l10n.prevPage, style: const TextStyle(color: Colors.white)),
                                    ),
                                    TextButton.icon(
                                      onPressed: pageVal < _totalPages - 1 ? _nextPage : null,
                                      icon: const Icon(Icons.chevron_right, color: Colors.white),
                                      label: Text(context.l10n.nextPage, style: const TextStyle(color: Colors.white)),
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

