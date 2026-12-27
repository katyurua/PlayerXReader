import 'dart:async';

import 'package:flutter/material.dart';

import '../services/mini_audio_player_service.dart';

/// 文件浏览器底部悬浮圆角矩形音乐控制栏。
/// 点击主体可无缝返回全屏播放页，点击右侧关闭按钮将完全停止播放并释放资源。
class MiniAudioPlayerBar extends StatelessWidget {
  final VoidCallback onExpand;
  final bool useBottomSafeArea;

  const MiniAudioPlayerBar({
    super.key,
    required this.onExpand,
    this.useBottomSafeArea = true,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final bg = isDark ? const Color(0xF020232F) : const Color(0xF5FFFFFF);
    final fg = isDark ? Colors.white : Colors.black87;
    final subFg = isDark ? Colors.white60 : Colors.black54;
    final borderColor = isDark
        ? Colors.white.withValues(alpha: 0.12)
        : Colors.black.withValues(alpha: 0.08);
    const barRadius = 14.0;

    return ValueListenableBuilder<MiniAudioState?>(
      valueListenable: MiniAudioPlayerService.instance.state,
      builder: (context, s, _) {
        if (s == null) return const SizedBox.shrink();
        final totalMs = s.duration.inMilliseconds;
        final progress = totalMs > 0
            ? (s.position.inMilliseconds / totalMs).clamp(0.0, 1.0)
            : 0.0;

        return SafeArea(
          top: false,
          bottom: useBottomSafeArea,
          child: Padding(
            padding: EdgeInsets.fromLTRB(12, 4, 12, useBottomSafeArea ? 10 : 8),
            child: Material(
              color: Colors.transparent,
              child: InkWell(
                borderRadius: BorderRadius.circular(barRadius),
                onTap: onExpand,
                child: Container(
                  height: 58,
                  decoration: BoxDecoration(
                    color: bg,
                    borderRadius: BorderRadius.circular(barRadius),
                    border: Border.all(color: borderColor),
                    boxShadow: [
                      BoxShadow(
                        color: Colors.black.withValues(alpha: isDark ? 0.42 : 0.14),
                        blurRadius: 18,
                        offset: const Offset(0, 6),
                      ),
                    ],
                  ),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(barRadius),
                    child: Stack(
                      children: [
                        Row(
                          children: [
                            const SizedBox(width: 6),
                            IconButton(
                              visualDensity: VisualDensity.compact,
                              padding: EdgeInsets.zero,
                              constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
                              icon: Icon(Icons.fast_rewind_rounded, color: fg, size: 20),
                              onPressed: s.canGoPrev
                                  ? MiniAudioPlayerService.instance.playPrevious
                                  : null,
                            ),
                            IconButton(
                              visualDensity: VisualDensity.compact,
                              padding: EdgeInsets.zero,
                              constraints: const BoxConstraints(minWidth: 34, minHeight: 34),
                              icon: Icon(
                                s.isPlaying
                                    ? Icons.pause_rounded
                                    : Icons.play_arrow_rounded,
                                color: fg,
                                size: 25,
                              ),
                              onPressed: MiniAudioPlayerService.instance.togglePlayPause,
                            ),
                            IconButton(
                              visualDensity: VisualDensity.compact,
                              padding: EdgeInsets.zero,
                              constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
                              icon: Icon(Icons.fast_forward_rounded, color: fg, size: 20),
                              onPressed: s.canGoNext
                                  ? () => MiniAudioPlayerService.instance.playNext()
                                  : null,
                            ),
                            const SizedBox(width: 6),
                            ClipRRect(
                              borderRadius: BorderRadius.circular(8),
                              child: SizedBox(
                                width: 38,
                                height: 38,
                                child: s.coverBytes != null
                                    ? Image.memory(
                                        s.coverBytes!,
                                        fit: BoxFit.cover,
                                        cacheWidth: 96,
                                        gaplessPlayback: true,
                                      )
                                    : Container(
                                        color: const Color(0xFF4F8EF7)
                                            .withValues(alpha: 0.18),
                                        child: const Icon(
                                          Icons.music_note_rounded,
                                          size: 20,
                                          color: Color(0xFF4F8EF7),
                                        ),
                                      ),
                              ),
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Column(
                                mainAxisAlignment: MainAxisAlignment.center,
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  _MarqueeText(
                                    text: s.title,
                                    style: TextStyle(
                                      color: fg,
                                      fontSize: 13.5,
                                      fontWeight: FontWeight.w700,
                                    ),
                                  ),
                                  if (s.artist != null && s.artist!.isNotEmpty)
                                    Text(
                                      s.artist!,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        color: subFg,
                                        fontSize: 11.5,
                                      ),
                                    ),
                                ],
                              ),
                            ),
                            IconButton(
                              visualDensity: VisualDensity.compact,
                              tooltip: '停止并关闭',
                              icon: Icon(Icons.close_rounded, color: subFg, size: 20),
                              onPressed: () {
                                MiniAudioPlayerService.instance.stopAndDispose();
                              },
                            ),
                            const SizedBox(width: 4),
                          ],
                        ),
                        Positioned(
                          left: 12,
                          right: 12,
                          bottom: 2,
                          child: ClipRRect(
                            borderRadius: BorderRadius.circular(2),
                            child: LinearProgressIndicator(
                              value: progress,
                              minHeight: 2.2,
                              backgroundColor: fg.withValues(alpha: 0.10),
                              valueColor: const AlwaysStoppedAnimation<Color>(
                                Color(0xFF4F8EF7),
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

/// 歌名超长时自动平滑横向滚动（跑马灯），短文本保持静态零开销。
class _MarqueeText extends StatefulWidget {
  final String text;
  final TextStyle style;
  final double gap;
  final double speedPxPerSec;

  const _MarqueeText({
    required this.text,
    required this.style,
    this.gap = 40.0,
    this.speedPxPerSec = 36.0,
  });

  @override
  State<_MarqueeText> createState() => _MarqueeTextState();
}

class _MarqueeTextState extends State<_MarqueeText> {
  final ScrollController _scrollCtrl = ScrollController();
  bool _running = false;
  int _generation = 0;

  @override
  void didUpdateWidget(covariant _MarqueeText oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.text != widget.text) {
      _generation++;
      _running = false;
      if (_scrollCtrl.hasClients) {
        _scrollCtrl.jumpTo(0);
      }
    }
  }

  @override
  void dispose() {
    _generation++;
    _scrollCtrl.dispose();
    super.dispose();
  }

  void _startLoopIfNeeded(double scrollDistance) {
    if (_running || scrollDistance <= 0) return;
    _running = true;
    final gen = _generation;
    Future<void>(() async {
      while (mounted && gen == _generation) {
        await Future<void>.delayed(const Duration(milliseconds: 1400));
        if (!mounted || gen != _generation || !_scrollCtrl.hasClients) break;
        final durationMs = (scrollDistance / widget.speedPxPerSec * 1000)
            .round()
            .clamp(1200, 30000);
        try {
          await _scrollCtrl.animateTo(
            scrollDistance,
            duration: Duration(milliseconds: durationMs),
            curve: Curves.linear,
          );
        } catch (_) {
          break;
        }
        if (!mounted || gen != _generation || !_scrollCtrl.hasClients) break;
        await Future<void>.delayed(const Duration(milliseconds: 600));
        if (!mounted || gen != _generation || !_scrollCtrl.hasClients) break;
        _scrollCtrl.jumpTo(0);
      }
      if (gen == _generation) {
        _running = false;
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final maxW = constraints.maxWidth;
        if (maxW <= 0 || !maxW.isFinite) {
          return Text(
            widget.text,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: widget.style,
          );
        }

        final painter = TextPainter(
          text: TextSpan(text: widget.text, style: widget.style),
          maxLines: 1,
          textDirection: Directionality.of(context),
          textScaler: MediaQuery.textScalerOf(context),
        )..layout();
        final textW = painter.width;
        painter.dispose();

        if (textW <= maxW + 1.0) {
          if (_running) {
            _generation++;
            _running = false;
          }
          return Text(
            widget.text,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: widget.style,
          );
        }

        final cycleDistance = textW + widget.gap;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _startLoopIfNeeded(cycleDistance);
        });

        return ShaderMask(
          blendMode: BlendMode.dstIn,
          shaderCallback: (rect) => const LinearGradient(
            begin: Alignment.centerLeft,
            end: Alignment.centerRight,
            colors: [
              Colors.transparent,
              Colors.white,
              Colors.white,
              Colors.transparent,
            ],
            stops: [0.0, 0.04, 0.92, 1.0],
          ).createShader(rect),
          child: SingleChildScrollView(
            controller: _scrollCtrl,
            scrollDirection: Axis.horizontal,
            physics: const NeverScrollableScrollPhysics(),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(widget.text, maxLines: 1, softWrap: false, style: widget.style),
                SizedBox(width: widget.gap),
                Text(widget.text, maxLines: 1, softWrap: false, style: widget.style),
              ],
            ),
          ),
        );
      },
    );
  }
}
