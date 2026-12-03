import 'dart:typed_data';

import 'package:flutter/material.dart';

/// 播放器模式 2 悬浮预览卡片：在屏幕中央显示拖动目标时间点与实时抽取的缩略图。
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
        child: Container(
          width: 192,
          padding: const EdgeInsets.all(8),
          decoration: BoxDecoration(
            color: const Color(0xDD141923),
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: Colors.white24, width: 0.8),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withValues(alpha: 0.5),
                blurRadius: 16,
              ),
            ],
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(8),
                child: Container(
                  width: 176,
                  height: 99,
                  color: const Color(0xFF0E1015),
                  child: imageBytes != null
                      ? Image.memory(
                          imageBytes!,
                          fit: BoxFit.cover,
                          gaplessPlayback: true,
                        )
                      : Center(
                          child: loading
                              ? const SizedBox(
                                  width: 22,
                                  height: 22,
                                  child: CircularProgressIndicator(strokeWidth: 2),
                                )
                              : const Icon(
                                  Icons.movie_outlined,
                                  color: Colors.white38,
                                  size: 28,
                                ),
                        ),
                ),
              ),
              const SizedBox(height: 6),
              Text(
                timeLabel,
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
