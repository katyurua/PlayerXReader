import 'package:flutter/material.dart';

import '../l10n/l10n_ext.dart';
import '../models/playback_settings.dart';
import '../services/seek_preview_service.dart';

/// 进度条预览调试悬浮层：半透明灰色背景 + 白色文字，实时显示生成进度、性能数据与日志。
class SeekPreviewDebugOverlay extends StatelessWidget {
  const SeekPreviewDebugOverlay({super.key});

  String _qualityLabel(BuildContext context, SeekPreviewQuality q) {
    final l = context.l10n;
    switch (q) {
      case SeekPreviewQuality.accurate:
        return l.seekQualAccShort;
      case SeekPreviewQuality.balanced:
        return l.seekQualBalShort;
      case SeekPreviewQuality.performance:
        return l.seekQualPerfShort;
    }
  }

  String _levelLabel(BuildContext context, SeekPreviewLevel lv) {
    final l = context.l10n;
    switch (lv) {
      case SeekPreviewLevel.off:
        return l.seekLvOffShort;
      case SeekPreviewLevel.conservative:
        return l.seekLvConShort;
      case SeekPreviewLevel.balanced:
        return l.seekLvBalShort;
      case SeekPreviewLevel.aggressive:
        return l.seekLvAggShort;
      case SeekPreviewLevel.test4:
        return '4路[测]';
      case SeekPreviewLevel.test5:
        return '5路[测]';
      case SeekPreviewLevel.test6:
        return '6路[测]';
    }
  }

  @override
  Widget build(BuildContext context) {
    return IgnorePointer(
      child: SafeArea(
        child: Align(
          alignment: Alignment.topLeft,
          child: Padding(
            padding: const EdgeInsets.only(top: 52, left: 12, right: 12),
            child: ValueListenableBuilder<SeekPreviewDebugStats>(
              valueListenable: SeekPreviewService.instance.debugStats,
              builder: (_, s, __) {
                final pct = s.totalFrames > 0
                    ? (s.cachedFrames * 100.0 / s.totalFrames).clamp(0.0, 100.0)
                    : 0.0;
                final memMb = (s.memoryBytes / (1024 * 1024)).toStringAsFixed(2);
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
                          'PREVIEW DEBUG | ${s.status} | 实际:${s.activeEngineLabel} (AVIO:${s.avioExtractedFrames}) | ${_qualityLabel(context, s.quality)} / ${_levelLabel(context, s.level)}',
                          style: const TextStyle(fontWeight: FontWeight.bold),
                        ),
                        const SizedBox(height: 4),
                        LinearProgressIndicator(
                          value: s.totalFrames > 0 ? (s.cachedFrames / s.totalFrames).clamp(0.0, 1.0) : 0.0,
                          minHeight: 4,
                          backgroundColor: Colors.white24,
                          color: Colors.white,
                        ),
                        const SizedBox(height: 4),
                        Text(
                          context.l10n.seekDebugLine1(s.cachedFrames, s.totalFrames, pct.toStringAsFixed(1), s.pendingFrames, s.intervalSec.toStringAsFixed(2)),
                        ),
                        Text(
                          context.l10n.seekDebugLine2(s.diskLoadedFrames, s.generatedFrames, memMb),
                        ),
                        Text(
                          context.l10n.seekDebugLine3(s.avgFrameMs.toStringAsFixed(0), s.lastFrameMs, s.framesPerSec.toStringAsFixed(2)),
                        ),
                        Text(
                          '索引:${s.usingKeyframeIndex ? '关键帧(FFprobe)' : '固定间隔'} | 持久化:${s.spriteStatus}',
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
