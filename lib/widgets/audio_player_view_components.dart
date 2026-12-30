part of 'audio_player_view.dart';

class _AmbientCoverBackground extends StatelessWidget {
  final Uint8List? coverBytes;

  const _AmbientCoverBackground({required this.coverBytes});

  @override
  Widget build(BuildContext context) {
    final bytes = coverBytes;
    if (bytes == null) {
      return const DecoratedBox(
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [
              Color(0xFF1E2235),
              Color(0xFF11131D),
              Color(0xFF0A0B10),
            ],
          ),
        ),
      );
    }
    return Stack(
      fit: StackFit.expand,
      children: [
        RepaintBoundary(
          child: ImageFiltered(
            imageFilter: ImageFilter.blur(sigmaX: 46, sigmaY: 46),
            child: Transform.scale(
              scale: 1.25,
              child: Image.memory(
                bytes,
                fit: BoxFit.cover,
                cacheWidth: 32,
                filterQuality: FilterQuality.low,
                gaplessPlayback: true,
              ),
            ),
          ),
        ),
        DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [
                Colors.black.withValues(alpha: 0.25),
                Colors.black.withValues(alpha: 0.42),
                Colors.black.withValues(alpha: 0.62),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

class _ArtworkFrame extends StatelessWidget {
  final Uint8List? coverBytes;
  final bool softBottomFade;
  final VoidCallback? onLongPress;

  const _ArtworkFrame({
    required this.coverBytes,
    required this.softBottomFade,
    this.onLongPress,
  });

  @override
  Widget build(BuildContext context) {
    final dpr = MediaQuery.devicePixelRatioOf(context);
    final screenWidth = MediaQuery.sizeOf(context).width;
    final coverCacheWidth = (screenWidth * dpr).round().clamp(512, 1080);
    final placeholder = Container(
      color: Colors.white.withValues(alpha: 0.08),
      child: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.music_note_rounded, color: Colors.white70, size: 72),
            if (onLongPress != null) ...[
              const SizedBox(height: 10),
              Text(
                '长按选择封面',
                style: TextStyle(
                  color: Colors.white.withValues(alpha: 0.48),
                  fontSize: 12.5,
                ),
              ),
            ],
          ],
        ),
      ),
    );
    final child = coverBytes != null
        ? Image.memory(
            coverBytes!,
            fit: BoxFit.cover,
            cacheWidth: coverCacheWidth,
            gaplessPlayback: true,
          )
        : (onLongPress != null
            ? GestureDetector(
                behavior: HitTestBehavior.opaque,
                onLongPress: onLongPress,
                child: placeholder,
              )
            : placeholder);

    final rounded = ClipRRect(
      borderRadius: BorderRadius.circular(18),
      child: AspectRatio(aspectRatio: 1, child: child),
    );

    if (softBottomFade) {
      return ShaderMask(
        shaderCallback: (rect) => const LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [Colors.white, Colors.white, Colors.transparent],
          stops: [0.0, 0.72, 1.0],
        ).createShader(rect),
        blendMode: BlendMode.dstIn,
        child: rounded,
      );
    }

    return DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(18),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.45),
            blurRadius: 36,
            offset: const Offset(0, 18),
          ),
        ],
      ),
      child: rounded,
    );
  }
}

class _ArtworkMini extends StatelessWidget {
  final Uint8List? coverBytes;

  const _ArtworkMini({required this.coverBytes});

  @override
  Widget build(BuildContext context) {
    if (coverBytes == null) {
      return Container(
        color: Colors.white.withValues(alpha: 0.12),
        child: const Icon(Icons.music_note_rounded, color: Colors.white70, size: 22),
      );
    }
    return Image.memory(coverBytes!, fit: BoxFit.cover, cacheWidth: 128, gaplessPlayback: true);
  }
}

class _LyricsScrollPane extends StatefulWidget {
  final LyricsDocument? lyrics;
  final Duration position;
  final ValueChanged<Duration> onSeek;
  final double fontSize;
  final double lineHeight;
  final double letterSpacing;
  final double lineSpacing;
  final bool centerAlign;
  final bool isAutoDownloading;

  const _LyricsScrollPane({
    required this.lyrics,
    required this.position,
    required this.onSeek,
    required this.fontSize,
    required this.lineHeight,
    required this.letterSpacing,
    required this.lineSpacing,
    required this.centerAlign,
    this.isAutoDownloading = false,
  });

  @override
  State<_LyricsScrollPane> createState() => _LyricsScrollPaneState();
}

class _LyricsScrollPaneState extends State<_LyricsScrollPane> {
  final ScrollController _scrollController = ScrollController();
  final Map<int, GlobalKey> _lineKeys = {};
  int _lastActiveIndex = -1;
  bool _userScrolling = false;
  Timer? _resumeTimer;

  GlobalKey _keyFor(int index) =>
      _lineKeys.putIfAbsent(index, () => GlobalKey());

  @override
  void initState() {
    super.initState();
    final active = widget.lyrics?.activeLineIndexAt(widget.position) ?? -1;
    if (active >= 0) {
      _lastActiveIndex = active;
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => _scrollToLine(active, animated: false),
      );
    }
  }

  @override
  void didUpdateWidget(covariant _LyricsScrollPane oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.lyrics != widget.lyrics) {
      _lineKeys.clear();
      _userScrolling = false;
      _resumeTimer?.cancel();
      final active = widget.lyrics?.activeLineIndexAt(widget.position) ?? -1;
      _lastActiveIndex = active;
      if (active >= 0) {
        WidgetsBinding.instance.addPostFrameCallback(
          (_) => _scrollToLine(active, animated: false),
        );
      } else if (_scrollController.hasClients) {
        _scrollController.jumpTo(0);
      }
      return;
    }
    final active = widget.lyrics?.activeLineIndexAt(widget.position) ?? -1;
    if (active != _lastActiveIndex && active >= 0) {
      _lastActiveIndex = active;
      if (!_userScrolling) {
        WidgetsBinding.instance.addPostFrameCallback((_) => _scrollToLine(active));
      }
    }
  }

  void _scrollToLine(
    int index, {
    bool animated = true,
    int attempts = 0,
  }) {
    if (!mounted || !_scrollController.hasClients) return;
    final doc = widget.lyrics;
    if (doc == null || index < 0 || index >= doc.lines.length) return;

    final ctx = _lineKeys[index]?.currentContext;
    if (ctx != null) {
      Scrollable.ensureVisible(
        ctx,
        alignment: 0.28,
        duration: animated ? const Duration(milliseconds: 360) : Duration.zero,
        curve: Curves.easeOutCubic,
      );
      return;
    }

    // 目标歌词行尚未被 ListView.builder 挂载到视口时，先按比例估算偏移 jumpTo 促使其挂载，
    // 再于下一帧通过 ensureVisible 精确对齐到视口目标位置。
    if (attempts >= 3) return;
    final pos = _scrollController.position;
    if (pos.maxScrollExtent <= 0) {
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => _scrollToLine(index, animated: animated, attempts: attempts + 1),
      );
      return;
    }
    final total = doc.lines.length;
    final ratio = total <= 1 ? 0.0 : index / (total - 1);
    final viewportOffset = pos.viewportDimension * 0.28;
    final approxItemOffset = pos.maxScrollExtent * ratio;
    final target = (approxItemOffset - (attempts == 0 ? 0.0 : viewportOffset * 0.2))
        .clamp(0.0, pos.maxScrollExtent);
    _scrollController.jumpTo(target);
    WidgetsBinding.instance.addPostFrameCallback(
      (_) => _scrollToLine(index, animated: animated, attempts: attempts + 1),
    );
  }

  @override
  void dispose() {
    _resumeTimer?.cancel();
    _scrollController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final doc = widget.lyrics;
    if (doc == null || doc.lines.isEmpty) {
      if (widget.isAutoDownloading) {
        return Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const SizedBox(
                width: 24,
                height: 24,
                child: CircularProgressIndicator(
                  strokeWidth: 2.2,
                  color: Colors.white70,
                ),
              ),
              const SizedBox(height: 12),
              Text(
                '正在后台搜索并下载歌词…',
                style: TextStyle(
                  color: Colors.white.withValues(alpha: 0.65),
                  fontSize: 15,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ],
          ),
        );
      }
      return Center(
        child: Text(
          '暂无歌词',
          style: TextStyle(
            color: Colors.white.withValues(alpha: 0.45),
            fontSize: 18,
            fontWeight: FontWeight.w500,
          ),
        ),
      );
    }

    final isSynced = doc.isSynced;
    final activeIdx = isSynced ? doc.activeLineIndexAt(widget.position) : -1;
    final baseFontSize = widget.fontSize;

    return NotificationListener<UserScrollNotification>(
      onNotification: (n) {
        if (!isSynced) return false;
        if (n.direction != ScrollDirection.idle) {
          _userScrolling = true;
          _resumeTimer?.cancel();
        } else {
          _resumeTimer?.cancel();
          _resumeTimer = Timer(const Duration(seconds: 3), () {
            if (!mounted) return;
            _userScrolling = false;
            if (_lastActiveIndex >= 0) {
              _scrollToLine(_lastActiveIndex);
            }
          });
        }
        return false;
      },
      child: ShaderMask(
        shaderCallback: (rect) => const LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [
            Colors.transparent,
            Colors.white,
            Colors.white,
            Colors.transparent,
          ],
          stops: [0.0, 0.1, 0.85, 1.0],
        ).createShader(rect),
        blendMode: BlendMode.dstIn,
        child: ListView.builder(
          controller: _scrollController,
          padding: const EdgeInsets.symmetric(vertical: 84, horizontal: 6),
          itemCount: isSynced ? doc.lines.length : doc.lines.length + 1,
          itemBuilder: (context, rawIndex) {
            if (!isSynced && rawIndex == 0) {
              return Padding(
                padding: const EdgeInsets.only(bottom: 16),
                child: Align(
                  alignment: widget.centerAlign
                      ? Alignment.center
                      : Alignment.centerLeft,
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 4,
                    ),
                    decoration: BoxDecoration(
                      color: Colors.white.withValues(alpha: 0.10),
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Text(
                      '纯文本歌词（无时间轴 · 可自由滚动）',
                      style: TextStyle(
                        color: Colors.white.withValues(alpha: 0.62),
                        fontSize: 12,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ),
                ),
              );
            }
            final index = isSynced ? rawIndex : rawIndex - 1;
            final line = doc.lines[index];
            final isActive = isSynced && index == activeIdx;
            final distance = activeIdx < 0 ? index : (index - activeIdx).abs();
            final double opacity = !isSynced
                ? 0.88
                : isActive
                    ? 1.0
                    : distance == 1
                        ? 0.46
                        : distance == 2
                            ? 0.30
                            : 0.18;
            final double scale = (!isSynced || isActive) ? 1.0 : 0.96;

            return GestureDetector(
              key: _keyFor(index),
              behavior: HitTestBehavior.opaque,
              onTap: isSynced
                  ? () {
                      _userScrolling = false;
                      _resumeTimer?.cancel();
                      widget.onSeek(line.time);
                    }
                  : null,
              child: Padding(
                padding: EdgeInsets.symmetric(vertical: widget.lineSpacing),
                child: AnimatedScale(
                  scale: scale,
                  alignment: widget.centerAlign ? Alignment.center : Alignment.centerLeft,
                  duration: const Duration(milliseconds: 240),
                  curve: Curves.easeOutCubic,
                  child: AnimatedOpacity(
                    opacity: opacity,
                    duration: const Duration(milliseconds: 220),
                    child: _buildLineText(
                      line: line,
                      isActive: isActive,
                      fontSize: baseFontSize,
                    ),
                  ),
                ),
              ),
            );
          },
        ),
      ),
    );
  }

  Widget _buildLineText({
    required LyricLine line,
    required bool isActive,
    required double fontSize,
  }) {
    if (line.text.isEmpty) {
      return const SizedBox(height: 18);
    }

    if (isActive && line.hasWordTiming) {
      return RichText(
        textAlign: widget.centerAlign ? TextAlign.center : TextAlign.start,
        text: TextSpan(
          style: TextStyle(
            fontSize: fontSize,
            fontWeight: FontWeight.w700,
            height: widget.lineHeight,
            letterSpacing: widget.letterSpacing,
          ),
          children: line.words.map((w) {
            final reached = widget.position >= w.start;
            return TextSpan(
              text: w.text,
              style: TextStyle(
                color: reached
                    ? Colors.white
                    : Colors.white.withValues(alpha: 0.42),
              ),
            );
          }).toList(),
        ),
      );
    }

    return Text(
      line.text,
      textAlign: widget.centerAlign ? TextAlign.center : TextAlign.start,
      style: TextStyle(
        color: Colors.white,
        fontSize: fontSize,
        fontWeight: isActive ? FontWeight.w700 : FontWeight.w600,
        height: widget.lineHeight,
        letterSpacing: widget.letterSpacing,
      ),
    );
  }
}
