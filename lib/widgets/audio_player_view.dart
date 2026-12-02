import 'dart:typed_data';

import 'package:flutter/material.dart';

/// 音频播放界面居中视图：无裁剪、无圆角自适应展示专辑原图及曲目名称。
class AudioPlayerView extends StatelessWidget {
  final String title;
  final Uint8List? coverBytes;

  const AudioPlayerView({
    super.key,
    required this.title,
    this.coverBytes,
  });

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.of(context).size;
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (coverBytes != null)
              ConstrainedBox(
                constraints: BoxConstraints(
                  maxWidth: size.width * 0.85,
                  maxHeight: size.height * 0.62,
                ),
                child: Image.memory(
                  coverBytes!,
                  fit: BoxFit.contain,
                  gaplessPlayback: true,
                ),
              )
            else
              const Icon(
                Icons.music_note_rounded,
                size: 96,
                color: Color(0xFF4F8EF7),
              ),
            const SizedBox(height: 16),
            Text(
              title,
              style: const TextStyle(color: Colors.white, fontSize: 18),
              textAlign: TextAlign.center,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
          ],
        ),
      ),
    );
  }
}
