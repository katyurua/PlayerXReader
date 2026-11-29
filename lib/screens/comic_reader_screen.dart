import 'dart:io';
import 'dart:typed_data';
import 'package:archive/archive.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../models/browser_item.dart';
import '../services/smb_service.dart';

enum ComicReadingMode { ltr, rtl, vertical }

class ComicReaderScreen extends StatefulWidget {
  final List<BrowserItem> comics;
  final int initialIndex;

  const ComicReaderScreen({
    super.key,
    required this.comics,
    required this.initialIndex,
  });

  @override
  State<ComicReaderScreen> createState() => _ComicReaderScreenState();
}

class _ComicReaderScreenState extends State<ComicReaderScreen> {
  late int _comicIndex;
  List<Uint8List> _pages = [];
  bool _loading = true;
  String? _error;
  double _downloadProgress = 0;

  int _currentPage = 0;
  bool _showControls = true;
  ComicReadingMode _mode = ComicReadingMode.ltr;
  late PageController _pageController;
  final ScrollController _scrollController = ScrollController();

  BrowserItem get _currentComic => widget.comics[_comicIndex];

  @override
  void initState() {
    super.initState();
    _comicIndex = widget.initialIndex;
    _pageController = PageController();
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    _loadComic();
  }

  Future<void> _loadComic() async {
    setState(() {
      _loading = true;
      _error = null;
      _downloadProgress = 0;
      _pages = [];
    });
    try {
      String localPath = _currentComic.path;
      if (_currentComic.sourceType == MediaSourceType.smb) {
        final dir = await getTemporaryDirectory();
        final tmp = File(
          p.join(dir.path, 'comic_cache_${_currentComic.cacheKey.hashCode}.cbz'),
        );
        if (!await tmp.exists()) {
          await SmbService.instance.downloadToFile(
            _currentComic.smbServerId!,
            _currentComic.path,
            tmp.path,
            onProgress: (rec, tot) {
              if (mounted && tot > 0) {
                setState(() => _downloadProgress = rec / tot);
              }
            },
          );
        }
        localPath = tmp.path;
      }

      final bytes = await File(localPath).readAsBytes();
      final archive = ZipDecoder().decodeBytes(bytes);
      final imageFiles = archive.files.where((f) {
        if (!f.isFile) return false;
        final n = f.name.toLowerCase();
        return n.endsWith('.jpg') ||
            n.endsWith('.jpeg') ||
            n.endsWith('.png') ||
            n.endsWith('.webp');
      }).toList()
        ..sort((a, b) => a.name.compareTo(b.name));

      final extracted = imageFiles.map((f) {
        final c = f.content;
        return c is Uint8List ? c : Uint8List.fromList(c);
      }).toList();

      final prefs = await SharedPreferences.getInstance();
      final savedPage =
          (prefs.getInt('comic_page_${_currentComic.cacheKey}') ?? 0)
              .clamp(0, extracted.isEmpty ? 0 : extracted.length - 1);

      if (!mounted) return;
      _pageController.dispose();
      _pageController = PageController(initialPage: savedPage);
      setState(() {
        _pages = extracted;
        _currentPage = savedPage;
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
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt('comic_page_${_currentComic.cacheKey}', page);
  }

  void _jumpToPage(int page) {
    if (_pages.isEmpty) return;
    final pIdx = page.clamp(0, _pages.length - 1);
    setState(() => _currentPage = pIdx);
    _savePage(pIdx);
    if (_mode != ComicReadingMode.vertical && _pageController.hasClients) {
      _pageController.jumpToPage(pIdx);
    }
  }

  @override
  void dispose() {
    _pageController.dispose();
    _scrollController.dispose();
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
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
                  CircularProgressIndicator(
                    value: _downloadProgress > 0 && _downloadProgress < 1
                        ? _downloadProgress
                        : null,
                  ),
                  const SizedBox(height: 12),
                  Text(
                    _downloadProgress > 0 && _downloadProgress < 1
                        ? '正在加载漫画 ${(_downloadProgress * 100).round()}%'
                        : '正在解析漫画...',
                    style: const TextStyle(color: Colors.white70),
                  ),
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
          else if (_pages.isEmpty)
            const Center(
              child: Text('压缩包内未找到图片', style: TextStyle(color: Colors.white)),
            )
          else
            GestureDetector(
              behavior: HitTestBehavior.translucent,
              onTap: () => setState(() => _showControls = !_showControls),
              child: _mode == ComicReadingMode.vertical
                  ? ListView.builder(
                      controller: _scrollController,
                      itemCount: _pages.length,
                      itemBuilder: (_, i) => InteractiveViewer(
                        minScale: 1.0,
                        maxScale: 4.0,
                        child: Image.memory(_pages[i], fit: BoxFit.fitWidth),
                      ),
                    )
                  : PageView.builder(
                      controller: _pageController,
                      reverse: _mode == ComicReadingMode.rtl,
                      itemCount: _pages.length,
                      onPageChanged: (i) {
                        setState(() => _currentPage = i);
                        _savePage(i);
                      },
                      itemBuilder: (_, i) => InteractiveViewer(
                        minScale: 1.0,
                        maxScale: 4.0,
                        child: Center(
                          child: Image.memory(_pages[i], fit: BoxFit.contain),
                        ),
                      ),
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
                            _currentComic.name,
                            style: const TextStyle(color: Colors.white, fontSize: 15),
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        PopupMenuButton<ComicReadingMode>(
                          icon: const Icon(Icons.menu_book_rounded, color: Colors.white),
                          tooltip: '阅读模式',
                          onSelected: (m) => setState(() => _mode = m),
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
                  if (_pages.isNotEmpty)
                    Container(
                      color: Colors.black54,
                      padding: const EdgeInsets.fromLTRB(16, 4, 16, 10),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Row(
                            children: [
                              Text(
                                '${_currentPage + 1} / ${_pages.length}',
                                style: const TextStyle(color: Colors.white),
                              ),
                              Expanded(
                                child: Slider(
                                  value: _currentPage.toDouble(),
                                  min: 0,
                                  max: (_pages.length - 1)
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
                                onPressed: _comicIndex > 0
                                    ? () {
                                        _comicIndex--;
                                        _loadComic();
                                      }
                                    : null,
                                icon: const Icon(Icons.skip_previous, color: Colors.white),
                                label: const Text('上一话', style: TextStyle(color: Colors.white)),
                              ),
                              TextButton.icon(
                                onPressed: _comicIndex < widget.comics.length - 1
                                    ? () {
                                        _comicIndex++;
                                        _loadComic();
                                      }
                                    : null,
                                icon: const Icon(Icons.skip_next, color: Colors.white),
                                label: const Text('下一话', style: TextStyle(color: Colors.white)),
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
    );
  }
}
