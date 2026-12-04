import 'dart:typed_data';

import 'package:flutter/material.dart';

/// 播放器拖动/手势滑动悬浮预览：
/// 无深色外框与边框，通过柔和阴影将自适应宽高比的预览图（长边 240p）与下方时间文字从视频画面中区分开。
class SeekPreviewOverlay extends StatelessWidget {
  final String timeLabel;
  final Uint8List? imageBytes;
  final bool loading;

  const SeekPreviewOverlay({
    super.key,
    required this.timeLabel,
    this.imageBytes,
    this.loading = false,
  });

  @override
  Widget build(BuildContext context) {
    return IgnorePointer(
      child: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(8),
                boxShadow: [
                  BoxShadow(
                    color: Colors.black.withValues(alpha: 0.48),
                    blurRadius: 18,
                    spreadRadius: 1,
                    offset: const Offset(0, 4),
                  ),
                  BoxShadow(
                    color: Colors.black.withValues(alpha: 0.24),
                    blurRadius: 6,
                    offset: const Offset(0, 1),
                  ),
                ],
              ),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(8),
                child: imageBytes != null
                    ? ConstrainedBox(
                        constraints: const BoxConstraints(
                          maxWidth: 184,
                          maxHeight: 184,
                        ),
                        child: Image.memory(
                          imageBytes!,
                          fit: BoxFit.contain,
                          gaplessPlayback: true,
                        ),
                      )
                    : Container(
                        width: 160,
                        height: 90,
                        color: Colors.black.withValues(alpha: 0.28),
                        child: Center(
                          child: loading
                              ? const SizedBox(
                                  width: 22,
                                  height: 22,
                                  child: CircularProgressIndicator(strokeWidth: 2),
                                )
                              : const Icon(
                                  Icons.movie_outlined,
                                  color: Colors.white54,
                                  size: 28,
                                ),
                        ),
                      ),
              ),
            ),
            const SizedBox(height: 8),
            Text(
              timeLabel,
              style: TextStyle(
                color: Colors.white,
                fontSize: 13,
                fontWeight: FontWeight.w600,
                shadows: [
                  Shadow(
                    color: Colors.black.withValues(alpha: 0.7),
                    blurRadius: 8,
                    offset: const Offset(0, 1.5),
                  ),
                  Shadow(
                    color: Colors.black.withValues(alpha: 0.4),
                    blurRadius: 16,
                    offset: const Offset(0, 3),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
