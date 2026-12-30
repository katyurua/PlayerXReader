import 'package:flutter/material.dart';

/// 长按倍速时的极简下滑锁定/解除指示器（小尺寸、无数字）。
class LongPressSpeedLockIndicator extends StatelessWidget {
  final String speedLabel;
  final double progress;
  final bool willUnlock;
  final bool triggered;

  const LongPressSpeedLockIndicator({
    super.key,
    required this.speedLabel,
    required this.progress,
    required this.willUnlock,
    required this.triggered,
  });

  @override
  Widget build(BuildContext context) {
    final p = progress.clamp(0.0, 1.0);
    final accent = willUnlock
        ? const Color(0xFF34D399)
        : const Color(0xFF4F8EF7);
    const trackHeight = 28.0;
    const thumbSize = 7.0;
    final thumbTop = (trackHeight - thumbSize) * p;

    final targetIcon = triggered
        ? (willUnlock ? Icons.lock_open_rounded : Icons.lock_rounded)
        : (willUnlock ? Icons.lock_open_rounded : Icons.lock_outline_rounded);

    return AnimatedContainer(
      duration: const Duration(milliseconds: 120),
      curve: Curves.easeOut,
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.62),
        borderRadius: BorderRadius.circular(20),
        border: Border.all(
          color: triggered
              ? accent.withValues(alpha: 0.85)
              : Colors.white.withValues(alpha: 0.14 + 0.28 * p),
          width: triggered ? 1.3 : 0.8,
        ),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            triggered
                ? (willUnlock ? Icons.check_rounded : Icons.lock_rounded)
                : Icons.fast_forward_rounded,
            size: 15,
            color: triggered ? accent : Colors.white.withValues(alpha: 0.9),
          ),
          const SizedBox(height: 6),
          SizedBox(
            width: 14,
            height: trackHeight,
            child: Stack(
              alignment: Alignment.topCenter,
              children: [
                Container(
                  width: 2.5,
                  height: trackHeight,
                  decoration: BoxDecoration(
                    color: Colors.white.withValues(alpha: 0.2),
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
                Align(
                  alignment: Alignment.topCenter,
                  child: Container(
                    width: 2.5,
                    height: (trackHeight * p).clamp(2.5, trackHeight),
                    decoration: BoxDecoration(
                      color: accent,
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                ),
                Positioned(
                  top: thumbTop,
                  child: Container(
                    width: thumbSize,
                    height: thumbSize,
                    decoration: BoxDecoration(
                      color: Colors.white,
                      shape: BoxShape.circle,
                      boxShadow: [
                        BoxShadow(
                          color: accent.withValues(alpha: 0.75),
                          blurRadius: 5,
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 6),
          AnimatedScale(
            scale: triggered ? 1.18 : (0.92 + 0.12 * p),
            duration: const Duration(milliseconds: 120),
            curve: Curves.easeOutBack,
            child: Icon(
              targetIcon,
              size: 15,
              color: triggered
                  ? accent
                  : Colors.white.withValues(alpha: 0.65 + 0.35 * p),
            ),
          ),
        ],
      ),
    );
  }
}
