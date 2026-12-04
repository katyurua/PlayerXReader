import 'dart:typed_data';

import 'package:flutter/material.dart';

/// 播放器拖动进度条悬浮预览卡片：
/// 窗口形状与尺寸自适应预览图（长边 240p）的真实宽高比，横屏/竖屏均不裁剪。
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
                child: imageBytes != null
                    ? Container(
                        color: const Color(0xFF0E1015),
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
                        color: const Color(0xFF0E1015),
                        child: Center(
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
