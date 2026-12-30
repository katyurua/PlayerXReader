import 'dart:async';

import 'package:flutter/material.dart';

import '../l10n/l10n_ext.dart';
import '../services/mini_audio_player_service.dart';

/// 与底部导航栏同风格的音乐控制栏，视觉上从导航栏后方平滑弹出/收回。
/// 点击主体可无缝返回全屏播放页，点击右侧关闭按钮将完全停止播放并释放资源。
class MiniAudioPlayerBar extends StatefulWidget {
  final VoidCallback onExpand;
  final bool useBottomSafeArea;

  const MiniAudioPlayerBar({
    super.key,
    required this.onExpand,
    this.useBottomSafeArea = true,
  });

  @override
  State<MiniAudioPlayerBar> createState() => _MiniAudioPlayerBarState();
}

class _MiniAudioPlayerBarState extends State<MiniAudioPlayerBar> {
  MiniAudioState? _lastState;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;

    // 与 Material 3 NavigationBar 保持一致的色系与层次，略提亮一档以体现从导航栏后方弹出的叠加感
    final navBg = NavigationBarTheme.of(context).backgroundColor ??
        scheme.surfaceContainer;
    final bg = Color.alphaBlend(
      (isDark ? Colors.white : Colors.black).withValues(alpha: isDark ? 0.04 : 0.025),
      navBg,
    );
    final fg = scheme.onSurface;
    final subFg = scheme.onSurfaceVariant;
    final accent = scheme.primary;
    final topBorderColor = (isDark ? Colors.white : Colors.black)
        .withValues(alpha: isDark ? 0.10 : 0.08);
    final seamColor = (isDark ? Colors.black : Colors.black)
        .withValues(alpha: isDark ? 0.38 : 0.08);

    const topRadius = BorderRadius.zero;

    return ValueListenableBuilder<MiniAudioState?>(
      valueListenable: MiniAudioPlayerService.instance.state,
      builder: (context, s, _) {
        if (s != null) {
          _lastState = s;
        }
        final visible = s != null;
        final data = s ?? _lastState;

        return ClipRect(
          child: AnimatedSwitcher(
            duration: const Duration(milliseconds: 260),
            switchInCurve: Curves.easeOutCubic,
            switchOutCurve: Curves.easeInCubic,
            transitionBuilder: (child, anim) {
              return SizeTransition(
                sizeFactor: anim,
                axisAlignment: -1.0,
                child: SlideTransition(
                  position: Tween<Offset>(
                    begin: const Offset(0, 1),
                    end: Offset.zero,
                  ).animate(anim),
                  child: child,
                ),
              );
            },
            child: !visible || data == null
                ? const SizedBox.shrink(key: ValueKey('mini_empty'))
                : _buildBar(
                    key: const ValueKey('mini_visible'),
                    s: data,
                    bg: bg,
                    fg: fg,
                    subFg: subFg,
                    accent: accent,
                    topBorderColor: topBorderColor,
                    seamColor: seamColor,
                    topRadius: topRadius,
                    isDark: isDark,
                  ),
          ),
        );
      },
    );
  }

  Widget _buildBar({
    required Key key,
    required MiniAudioState s,
    required Color bg,
    required Color fg,
    required Color subFg,
    required Color accent,
    required Color topBorderColor,
    required Color seamColor,
    required BorderRadius topRadius,
    required bool isDark,
  }) {
    final totalMs = s.duration.inMilliseconds;
    final progress = totalMs > 0
        ? (s.position.inMilliseconds / totalMs).clamp(0.0, 1.0)
        : 0.0;

    return SafeArea(
      key: key,
      top: false,
      bottom: widget.useBottomSafeArea,
      child: Material(
        color: Colors.transparent,
        child: Container(
          height: 56,
          decoration: BoxDecoration(
            color: bg,
            borderRadius: topRadius,
            border: Border(
              top: BorderSide(color: topBorderColor, width: 0.8),
            ),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withValues(alpha: isDark ? 0.34 : 0.09),
                blurRadius: 12,
                offset: const Offset(0, -3),
              ),
            ],
          ),
          child: ClipRRect(
            borderRadius: topRadius,
            child: InkWell(
              borderRadius: topRadius,
              onTap: widget.onExpand,
              child: Stack(
                children: [
                  Row(
                    children: [
                      const SizedBox(width: 12),
                      ClipRRect(
                        borderRadius: BorderRadius.circular(8),
                        child: SizedBox(
                          width: 36,
                          height: 36,
                          child: s.coverBytes != null
                              ? Image.memory(
                                  s.coverBytes!,
                                  fit: BoxFit.cover,
                                  cacheWidth: 96,
                                  gaplessPlayback: true,
                                )
                              : Container(
                                  color: accent.withValues(alpha: 0.16),
                                  child: Icon(
                                    Icons.music_note_rounded,
                                    size: 20,
                                    color: accent,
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
                      const SizedBox(width: 4),
                      IconButton(
                        visualDensity: VisualDensity.compact,
                        padding: EdgeInsets.zero,
                        constraints:
                            const BoxConstraints(minWidth: 32, minHeight: 32),
                        icon:
                            Icon(Icons.fast_rewind_rounded, color: fg, size: 20),
                        onPressed: s.canGoPrev
                            ? MiniAudioPlayerService.instance.playPrevious
                            : null,
                      ),
                      IconButton(
                        visualDensity: VisualDensity.compact,
                        padding: EdgeInsets.zero,
                        constraints:
                            const BoxConstraints(minWidth: 36, minHeight: 36),
                        icon: AnimatedSwitcher(
                          duration: const Duration(milliseconds: 160),
                          transitionBuilder: (child, anim) => ScaleTransition(
                            scale: anim,
                            child: FadeTransition(opacity: anim, child: child),
                          ),
                          child: Icon(
                            s.isPlaying
                                ? Icons.pause_rounded
                                : Icons.play_arrow_rounded,
                            key: ValueKey<bool>(s.isPlaying),
                            color: fg,
                            size: 26,
                          ),
                        ),
                        onPressed:
                            MiniAudioPlayerService.instance.togglePlayPause,
                      ),
                      IconButton(
                        visualDensity: VisualDensity.compact,
                        padding: EdgeInsets.zero,
                        constraints:
                            const BoxConstraints(minWidth: 32, minHeight: 32),
                        icon: Icon(Icons.fast_forward_rounded,
                            color: fg, size: 20),
                        onPressed: s.canGoNext
                            ? () => MiniAudioPlayerService.instance.playNext()
                            : null,
                      ),
                      IconButton(
                        visualDensity: VisualDensity.compact,
                        padding: EdgeInsets.zero,
                        constraints:
                            const BoxConstraints(minWidth: 32, minHeight: 32),
                        tooltip: context.l10n.stopAndCloseTooltip,
                        icon: Icon(Icons.close_rounded, color: subFg, size: 19),
                        onPressed: () {
                          MiniAudioPlayerService.instance.stopAndDispose();
                        },
                      ),
                      const SizedBox(width: 6),
                    ],
                  ),
                  // 顶部细进度条，避免与底部导航栏选中胶囊在视觉上抢焦点
                  Positioned(
                    left: 0,
                    right: 0,
                    top: 0,
                    child: LinearProgressIndicator(
                      value: progress,
                      minHeight: 2.2,
                      backgroundColor: fg.withValues(alpha: 0.08),
                      valueColor: AlwaysStoppedAnimation<Color>(accent),
                    ),
                  ),
                  // 底部轻量分隔线
                  Positioned(
                    left: 0,
                    right: 0,
                    bottom: 0,
                    child: Container(
                      height: 0.6,
                      color: seamColor,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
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
                Text(widget.text,
                    maxLines: 1, softWrap: false, style: widget.style),
                SizedBox(width: widget.gap),
                Text(widget.text,
                    maxLines: 1, softWrap: false, style: widget.style),
              ],
            ),
          ),
        );
      },
    );
  }
}
