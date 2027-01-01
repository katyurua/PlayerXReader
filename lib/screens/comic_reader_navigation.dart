part of 'comic_reader_screen.dart';

extension _ComicReaderNavigation on _ComicReaderScreenState {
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
    final savedVol = await AppDatabase.instance.getKv('comic_volume_key_turn_v1');
    _volumeKeyPageTurn = savedVol == '1';
    final savedEye = await AppDatabase.instance.getKv('comic_eye_care_opacity_v1');
    if (savedEye != null) {
      _eyeCareOpacity = (double.tryParse(savedEye) ?? 0.0).clamp(0.0, 0.45);
    }
    unawaited(_ComicReaderScreenState._volumeKeyChannel.invokeMethod('setIntercept', _volumeKeyPageTurn));
    await _loadBookmarks();
    ComicDownscaleService.instance.syncConfig(_settings);
    await _loadComic();
  }

  String get _bookmarksKvKey => 'comic_bookmarks_${_currentComic.cacheKey}';

  Future<void> _loadBookmarks() async {
    try {
      final raw = await AppDatabase.instance.getKv(_bookmarksKvKey);
      if (raw != null && raw.isNotEmpty) {
        final list = (jsonDecode(raw) as List)
            .map((e) => (e as num).toInt())
            .toSet()
            .toList()
          ..sort();
        if (mounted) {
          _setState(() => _bookmarks = list);
        } else {
          _bookmarks = list;
        }
        return;
      }
    } catch (e) {
      // ignore: avoid_print
      print('[COMIC_READER_NAVIGATION] 捕获异常(L45): $e');
    }
    if (mounted) _setState(() => _bookmarks = []);
  }

  Future<void> _saveBookmarks() async {
    await AppDatabase.instance.setKv(_bookmarksKvKey, jsonEncode(_bookmarks));
  }

  Future<void> _toggleBookmarkCurrentPage() async {
    final p = _currentPage;
    _setState(() {
      if (_bookmarks.contains(p)) {
        _bookmarks.remove(p);
      } else {
        _bookmarks.add(p);
        _bookmarks.sort();
      }
    });
    await _saveBookmarks();
    if (!mounted) return;
    final added = _bookmarks.contains(p);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        duration: const Duration(milliseconds: 900),
        content: Text(added ? '已添加第 ${p + 1} 页书签' : '已移除第 ${p + 1} 页书签'),
      ),
    );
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
    _setState(() {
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

      // 原生模式仅等待首图数据就绪即刻渲染；纹理预解码与相邻页预取异步进行，避免阻塞首屏
      Uint8List? initBytes;
      if (!_useWebViewStrip && reader.pageCount > 0) {
        initBytes = await reader.getPage(savedPage);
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
      _setState(() {
        _reader = reader;
        _webSessionToken = token;
        _webViewUrl = webUrl;
        _totalPages = reader.pageCount;
        _currentPage = savedPage;
        _pageNotifier.value = savedPage;
        _loading = false;
      });
      if (initBytes != null && mounted) {
        unawaited(precacheImage(MemoryImage(initBytes), context).catchError((_) {}));
      }
      if (!_useWebViewStrip && reader.pageCount > 0) {
        _precacheNeighbors(savedPage);
      }
      unawaited(_savePage(savedPage));
      if (_settings.autoDownscale) {
        _scheduleFullDownscale(savedPage);
      }
    } catch (e) {
      if (mounted) {
        _setState(() {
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
    if (_mode != ComicReadingMode.vertical) _setState(() {});
    _savePage(target);
    if (_settings.autoDownscale) _scheduleFullDownscale(target);
    if (_mode != ComicReadingMode.vertical &&
        _pageController != null &&
        _pageController!.hasClients) {
      _pageController!.jumpToPage(target);
    } else if (_useWebViewStrip) {
      _webStripKey.currentState?.scrollToPage(target);
    } else if (_mode == ComicReadingMode.vertical) {
      _nativeStripKey.currentState?.scrollToPage(target);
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
    _setState(() => _slideshowActive = true);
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
      _setState(() => _slideshowActive = false);
    }
  }

  void _handleTapUp(TapUpDetails details, Size size) {
    if (_isZoomed) return;


    final nx = details.localPosition.dx / size.width;
    final ny = details.localPosition.dy / size.height;

    // Center 30% zone (0.35..0.65 x 0.35..0.65) toggles menu
    if (nx >= 0.35 && nx <= 0.65 && ny >= 0.35 && ny <= 0.65) {
      _setState(() => _showControls = !_showControls);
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

    _setState(() => _showControls = !_showControls);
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
    _setState(() {});
    if (dsChanged) {
      _stopBackgroundDownscale();
      if (next.autoDownscale) {
        _scheduleFullDownscale(_currentPage);
      }
    }
    await next.save();
    if (restartSlide) _startSlideshow();
  }
}
