import 'package:flutter/material.dart';

import '../l10n/l10n_ext.dart';
import '../models/comic_settings.dart';
import '../services/comic_downscale_service.dart';

/// 漫画阅读器 Downscale 调试悬浮层：半透明灰色背景 + 白色文字，实时显示处理性能与日志。
class ComicDownscaleDebugOverlay extends StatelessWidget {
  const ComicDownscaleDebugOverlay({super.key});

  String _algoShort(ComicDownscaleAlgorithm alg) {
    switch (alg) {
      case ComicDownscaleAlgorithm.nearest:
        return 'Nearest';
      case ComicDownscaleAlgorithm.linear:
        return 'Bilinear';
      case ComicDownscaleAlgorithm.bicubic:
        return 'Bicubic';
      case ComicDownscaleAlgorithm.lanczos:
        return 'Lanczos3';
    }
  }

  @override
  Widget build(BuildContext context) {
    return IgnorePointer(
      child: SafeArea(
        child: Align(
          alignment: Alignment.topLeft,
          child: Padding(
            padding: const EdgeInsets.only(top: 56, left: 12, right: 12),
            child: ValueListenableBuilder<ComicDownscaleDebugStats>(
              valueListenable: ComicDownscaleService.instance.debugStats,
              builder: (_, s, __) {
                final inMb = (s.totalInputBytes / (1024 * 1024)).toStringAsFixed(2);
                final outMb = (s.totalOutputBytes / (1024 * 1024)).toStringAsFixed(2);
                final savedPct = s.totalInputBytes > 0
                    ? ((s.totalInputBytes - s.totalOutputBytes) * 100.0 / s.totalInputBytes)
                        .clamp(-999.0, 100.0)
                        .toStringAsFixed(1)
                    : '0.0';
                final l = context.l10n;
                final status = !s.enabled
                    ? l.downscaleDebugStateOff
                    : (s.activeTasks > 0
                        ? l.downscaleDebugStateRunning
                        : l.downscaleDebugStateIdle);
                final fmtTag = s.format == ComicDownscaleFormat.png
                    ? 'PNG'
                    : '${s.format.name.toUpperCase()} q${s.quality}';

                return Container(
                  constraints: const BoxConstraints(maxWidth: 360),
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: const Color(0xA64A4D52), // 半透明灰色背景
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: Colors.white24, width: 0.8),
                  ),
                  child: DefaultTextStyle(
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 11,
                      height: 1.35,
                      fontFamily: 'monospace',
                    ),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'DOWNSCALE DEBUG | $status | ${s.targetShortEdge}p / ${_algoShort(s.algorithm)} / $fmtTag',
                          style: const TextStyle(fontWeight: FontWeight.bold),
                        ),
                        const SizedBox(height: 4),
                        Text(
                          l.downscaleDebugLine1(s.activeTasks, s.concurrency, s.waitingTasks, s.totalProcessed, s.downscaledCount, s.skippedCount),
                        ),
                        Text(
                          l.downscaleDebugLine2(inMb, outMb, savedPct),
                        ),
                        Text(
                          l.downscaleDebugLine3(s.avgProcessMs.toStringAsFixed(0), s.lastProcessMs),
                        ),
                        if (s.logs.isNotEmpty) ...[
                          const Divider(color: Colors.white24, height: 8),
                          for (final line in s.logs)
                            Text(
                              line,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                        ],
                      ],
                    ),
                  ),
                );
              },
            ),
          ),
        ),
      ),
    );
  }
}
