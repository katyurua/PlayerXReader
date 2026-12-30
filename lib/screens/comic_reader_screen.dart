import 'dart:async';
import 'package:flutter/material.dart';
import 'dart:convert';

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
import '../widgets/native_comic_strip_view.dart';
import '../widgets/web_comic_strip_view.dart';

part 'comic_reader_navigation.dart';
part 'comic_reader_sheets.dart';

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
  final GlobalKey<WebComicStripViewState> _webStripKey = GlobalKey<WebComicStripViewState>();
  final GlobalKey<NativeComicStripViewState> _nativeStripKey = GlobalKey<NativeComicStripViewState>();
  String? _webSessionToken;
  String? _webViewUrl;
  ComicSettings _settings = const ComicSettings();
  final ComicDownscaleScheduler _downscaleScheduler = ComicDownscaleScheduler();

  bool _slideshowActive = false;
  Timer? _slideshowTimer;

  bool _isZoomed = false;
  final TransformationController _transformCtrl = TransformationController();
  PageController? _pageController;

  static const MethodChannel _volumeKeyChannel =
      MethodChannel('com.katyurua.playerxreader/volume_keys');
  bool _volumeKeyPageTurn = false;
  double _eyeCareOpacity = 0.0; // 0.0 ~ 0.45 暖色护眼遮罩强度
  List<int> _bookmarks = [];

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
    _volumeKeyChannel.setMethodCallHandler((call) async {
      if (call.method == 'onVolumeKey' && mounted && _volumeKeyPageTurn) {
        if (call.arguments == 'up') {
          _prevPage();
        } else if (call.arguments == 'down') {
          _nextPage();
        }
      }
    });
    _initAndLoad();
  }


  @override
  void dispose() {
    _stopBackgroundDownscale();
    _slideshowTimer?.cancel();
    _pageNotifier.dispose();
    _transformCtrl.dispose();
    _pageController?.dispose();
    if (_webSessionToken != null) {
      SmbStreamProxy.instance.unregisterComicSource(_webSessionToken!);
    }
    _reader?.close();
    PaintingBinding.instance.imageCache.clearLiveImages();
    if (PaintingBinding.instance.imageCache.currentSizeBytes > 32 * 1024 * 1024) {
      PaintingBinding.instance.imageCache.clear();
    }
    unawaited(_volumeKeyChannel.invokeMethod('setIntercept', false));
    _volumeKeyChannel.setMethodCallHandler(null);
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
                if (_mode == ComicReadingMode.vertical) {
                  return NativeComicStripView(
                    key: _nativeStripKey,
                    reader: _reader!,
                    initialPage: _currentPage,
                    settings: _settings,
                    onPageChanged: (page) {
                      if (!mounted || page == _currentPage) return;
                      _currentPage = page;
                      _pageNotifier.value = page;
                      _savePage(page);
                      if (_settings.autoDownscale) _scheduleFullDownscale(page);
                    },
                    onTap: (pos, sz) {
                      if (!mounted) return;
                      final ny = pos.dy / sz.height;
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
                return GestureDetector(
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
                        child: PageView.builder(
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
                );
              },
            ),

          if (_settings.downscaleDebug)
            const ComicDownscaleDebugOverlay(),

          if (_eyeCareOpacity > 0.005)
            IgnorePointer(
              child: Container(
                color: const Color(0xFFFFB74D).withValues(alpha: _eyeCareOpacity),
              ),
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
                          tooltip: context.l10n.slideshowTooltip,
                          onPressed: _toggleSlideshow,
                        ),
                        IconButton(
                          icon: Icon(
                            _bookmarks.contains(_currentPage)
                                ? Icons.bookmark_rounded
                                : Icons.bookmark_border_rounded,
                            color: _bookmarks.contains(_currentPage)
                                ? const Color(0xFFFFC857)
                                : Colors.white,
                          ),
                          tooltip: '书签与护眼/音量键翻页',
                          onPressed: _showBookmarksAndComfortSheet,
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

  void _setState(VoidCallback fn) => setState(fn);
}

