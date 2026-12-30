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
  final ValueNotifier<double> _progressNotifier = ValueNotifier<double>(0.0);

  @override
  void dispose() {
    _progressNotifier.dispose();
    super.dispose();
  }

  static double _calcProgress(MiniAudioState s) {
    final totalMs = s.duration.inMilliseconds;
    return totalMs > 0
        ? (s.position.inMilliseconds / totalMs).clamp(0.0, 1.0)
        : 0.0;
  }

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

    return RepaintBoundary(
      child: ValueListenableBuilder<MiniAudioState?>(
        valueListenable: MiniAudioPlayerService.instance.state,
        builder: (context, s, _) {
          if (s != null) {
            _progressNotifier.value = _calcProgress(s);
            final prev = _lastState;
            // 仅当结构性字段变化时才重建整个控制栏，250ms 进度刷新仅驱动顶部细进度条
            final sameStructure = prev != null &&
                prev.item.cacheKey == s.item.cacheKey &&
                prev.title == s.title &&
                prev.artist == s.artist &&
                identical(prev.coverBytes, s.coverBytes) &&
                prev.isPlaying == s.isPlaying &&
                prev.canGoPrev == s.canGoPrev &&
                prev.canGoNext == s.canGoNext;
            if (!sameStructure) {
              _lastState = s;
            }
          }
          final visible = s != null;
          final data = _lastState;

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
      ),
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
                              fadeColor: bg,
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
                  // 顶部细进度条（仅监听 _progressNotifier，独立 RepaintBoundary，零外层重建）
                  Positioned(
                    left: 0,
                    right: 0,
                    top: 0,
                    child: RepaintBoundary(
                      child: ValueListenableBuilder<double>(
                        valueListenable: _progressNotifier,
                        builder: (_, p, __) => LinearProgressIndicator(
                          value: p,
                          minHeight: 2.2,
                          backgroundColor: fg.withValues(alpha: 0.08),
                          valueColor: AlwaysStoppedAnimation<Color>(accent),
                        ),
                      ),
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
  final Color? fadeColor;
  final double gap;
  final double speedPxPerSec;

  const _MarqueeText({
    required this.text,
    required this.style,
    this.fadeColor,
    this.gap = 40.0,
    this.speedPxPerSec = 36.0,
  });

  @override
  State<_MarqueeText> createState() => _MarqueeTextState();
}

class _MarqueeTextState extends State<_MarqueeText>
    with SingleTickerProviderStateMixin {
  late final AnimationController _animCtrl;
  Animation<double>? _offsetAnim;

  String? _measuredText;
  TextStyle? _measuredStyle;
  TextDirection? _measuredDir;
  TextScaler? _measuredScaler;
  double _cachedTextW = 0.0;
  double _cachedTextH = 0.0;

  double _activeCycleDist = 0.0;
  double _activeSpeed = 0.0;
  bool _isAnimating = false;

  static const int _pauseMs = 1400;

  @override
  void initState() {
    super.initState();
    _animCtrl = AnimationController(vsync: this);
  }

  @override
  void didUpdateWidget(covariant _MarqueeText oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.text != widget.text ||
        oldWidget.style != widget.style ||
        oldWidget.gap != widget.gap ||
        oldWidget.speedPxPerSec != widget.speedPxPerSec) {
      _stopMarquee();
      _measuredText = null;
    }
  }

  @override
  void dispose() {
    _animCtrl.dispose();
    super.dispose();
  }

  Size _measureTextSize(
    String text,
    TextStyle style,
    TextDirection dir,
    TextScaler scaler,
  ) {
    if (_measuredText == text &&
        _measuredStyle == style &&
        _measuredDir == dir &&
        _measuredScaler == scaler) {
      return Size(_cachedTextW, _cachedTextH);
    }
    final painter = TextPainter(
      text: TextSpan(text: text, style: style),
      maxLines: 1,
      textDirection: dir,
      textScaler: scaler,
    )..layout();
    _cachedTextW = painter.width;
    _cachedTextH = painter.height;
    painter.dispose();
    _measuredText = text;
    _measuredStyle = style;
    _measuredDir = dir;
    _measuredScaler = scaler;
    return Size(_cachedTextW, _cachedTextH);
  }

  void _ensureMarquee(double cycleDistance) {
    if (_isAnimating &&
        (_activeCycleDist - cycleDistance).abs() < 0.5 &&
        _activeSpeed == widget.speedPxPerSec) {
      return;
    }
    final scrollMs =
        (cycleDistance / widget.speedPxPerSec * 1000).round().clamp(1200, 30000);
    final totalMs = _pauseMs + scrollMs;
    _activeCycleDist = cycleDistance;
    _activeSpeed = widget.speedPxPerSec;
    _animCtrl.duration = Duration(milliseconds: totalMs);
    _offsetAnim = TweenSequence<double>([
      TweenSequenceItem<double>(
        tween: ConstantTween<double>(0.0),
        weight: _pauseMs.toDouble(),
      ),
      TweenSequenceItem<double>(
        tween: Tween<double>(begin: 0.0, end: -cycleDistance),
        weight: scrollMs.toDouble(),
      ),
    ]).animate(_animCtrl);
    _isAnimating = true;
    _animCtrl
      ..reset()
      ..repeat();
  }

  void _stopMarquee() {
    if (_isAnimating) {
      _animCtrl.stop();
      _animCtrl.value = 0.0;
      _isAnimating = false;
    }
    _activeCycleDist = 0.0;
  }

  @override
  Widget build(BuildContext context) {
    final dir = Directionality.of(context);
    final scaler = MediaQuery.textScalerOf(context);
    return LayoutBuilder(
      builder: (context, constraints) {
        final maxW = constraints.maxWidth;
        if (maxW <= 0 || !maxW.isFinite) {
          _stopMarquee();
          return Text(
            widget.text,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: widget.style,
          );
        }

        final textSize = _measureTextSize(widget.text, widget.style, dir, scaler);
        final textW = textSize.width;
        final textH = textSize.height;
        if (textW <= maxW + 1.0 || textH <= 0) {
          _stopMarquee();
          return Text(
            widget.text,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: widget.style,
          );
        }

        final cycleDistance = textW + widget.gap;
        _ensureMarquee(cycleDistance);
        final anim = _offsetAnim!;
        final fadeColor = widget.fadeColor;

        final strip = Row(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            Text(
              widget.text,
              maxLines: 1,
              softWrap: false,
              style: widget.style,
            ),
            SizedBox(width: widget.gap),
            Text(
              widget.text,
              maxLines: 1,
              softWrap: false,
              style: widget.style,
            ),
          ],
        );

        // 使用显式有限高度 SizedBox + Stack/Positioned，避免 Column 无界高度下
        // OverflowBox 坍缩及 ShaderMask(dstIn) 离屏层导致长标题不显示或掉帧
        return RepaintBoundary(
          child: SizedBox(
            width: maxW,
            height: textH,
            child: ClipRect(
              child: Stack(
                clipBehavior: Clip.none,
                children: [
                  Positioned(
                    left: 0,
                    top: 0,
                    bottom: 0,
                    child: AnimatedBuilder(
                      animation: anim,
                      child: strip,
                      builder: (_, child) => Transform.translate(
                        offset: Offset(anim.value, 0),
                        child: child,
                      ),
                    ),
                  ),
                  if (fadeColor != null) ...[
                    Positioned(
                      left: 0,
                      top: 0,
                      bottom: 0,
                      width: 6,
                      child: IgnorePointer(
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                            gradient: LinearGradient(
                              begin: Alignment.centerLeft,
                              end: Alignment.centerRight,
                              colors: [
                                fadeColor,
                                fadeColor.withValues(alpha: 0.0),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                    Positioned(
                      right: 0,
                      top: 0,
                      bottom: 0,
                      width: 16,
                      child: IgnorePointer(
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                            gradient: LinearGradient(
                              begin: Alignment.centerLeft,
                              end: Alignment.centerRight,
                              colors: [
                                fadeColor.withValues(alpha: 0.0),
                                fadeColor,
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}
