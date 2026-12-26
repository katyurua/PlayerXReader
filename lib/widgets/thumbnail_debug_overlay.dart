import 'package:flutter/material.dart';

import '../l10n/l10n_ext.dart';
import '../services/thumbnail_service.dart';

/// 文件管理器缩略图调试悬浮层：半透明灰色背景 + 白色文字，实时显示提取引擎、缓存命中与性能日志。
class ThumbnailDebugOverlay extends StatelessWidget {
  const ThumbnailDebugOverlay({super.key});

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    return Positioned.fill(
      child: IgnorePointer(
        child: SafeArea(
        child: Align(
          alignment: Alignment.bottomLeft,
          child: Padding(
            padding: const EdgeInsets.only(left: 12, right: 12, bottom: 16),
            child: ValueListenableBuilder<ThumbnailDebugStats>(
              valueListenable: ThumbnailService.instance.debugStats,
              builder: (_, s, __) {
                final parts = <String>[
                  if (s.avioEnabled) 'libsmb2+AVIO',
                  if (s.nativeEngine) 'Native',
                  'FFmpeg',
                ];
                final engineTag = parts.join('->');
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
                          'THUMB DEBUG | ${s.status} | $engineTag (${s.maxWorkers}w)',
                          style: const TextStyle(fontWeight: FontWeight.bold),
                        ),
                        const SizedBox(height: 4),
                        Text(
                          l.thumbDebugLine1(
                            s.queuedTasks,
                            s.activeWorkers,
                            s.memoryHits,
                            s.diskHits,
                          ),
                        ),
                        Text(
                          '${l.thumbDebugLine2(s.nativeExtracted, s.ffmpegExtracted, s.failedCount)} | AVIO:${s.avioExtracted}',
                        ),
                        Text('最近实际引擎: ${s.lastEngineLabel}'),
                        Text(
                          l.thumbDebugLine3(
                            s.avgExtractMs.toStringAsFixed(0),
                            s.lastExtractMs,
                          ),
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
      ),
    );
  }
}
