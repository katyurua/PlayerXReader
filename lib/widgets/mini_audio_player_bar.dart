import 'package:flutter/material.dart';

import '../services/mini_audio_player_service.dart';

/// 文件浏览器底部悬浮胶囊音乐控制栏（参考 Apple Music 风格）。
/// 点击主体可无缝返回全屏播放页，点击右侧关闭按钮将完全停止播放并释放资源。
class MiniAudioPlayerBar extends StatelessWidget {
  final VoidCallback onExpand;

  const MiniAudioPlayerBar({
    super.key,
    required this.onExpand,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final bg = isDark ? const Color(0xF020232F) : const Color(0xF5FFFFFF);
    final fg = isDark ? Colors.white : Colors.black87;
    final subFg = isDark ? Colors.white60 : Colors.black54;
    final borderColor = isDark
        ? Colors.white.withValues(alpha: 0.12)
        : Colors.black.withValues(alpha: 0.08);

    return ValueListenableBuilder<MiniAudioState?>(
      valueListenable: MiniAudioPlayerService.instance.state,
      builder: (context, s, _) {
        if (s == null) return const SizedBox.shrink();
        final totalMs = s.duration.inMilliseconds;
        final progress = totalMs > 0
            ? (s.position.inMilliseconds / totalMs).clamp(0.0, 1.0)
            : 0.0;

        return SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 0, 12, 10),
            child: Material(
              color: Colors.transparent,
              child: InkWell(
                borderRadius: BorderRadius.circular(28),
                onTap: onExpand,
                child: Container(
                  height: 58,
                  decoration: BoxDecoration(
                    color: bg,
                    borderRadius: BorderRadius.circular(28),
                    border: Border.all(color: borderColor),
                    boxShadow: [
                      BoxShadow(
                        color: Colors.black.withValues(alpha: isDark ? 0.42 : 0.14),
                        blurRadius: 18,
                        offset: const Offset(0, 6),
                      ),
                    ],
                  ),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(28),
                    child: Stack(
                      children: [
                        Row(
                          children: [
                            const SizedBox(width: 6),
                            IconButton(
                              visualDensity: VisualDensity.compact,
                              padding: EdgeInsets.zero,
                              constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
                              icon: Icon(Icons.fast_rewind_rounded, color: fg, size: 20),
                              onPressed: s.canGoPrev
                                  ? MiniAudioPlayerService.instance.playPrevious
                                  : null,
                            ),
                            IconButton(
                              visualDensity: VisualDensity.compact,
                              padding: EdgeInsets.zero,
                              constraints: const BoxConstraints(minWidth: 34, minHeight: 34),
                              icon: Icon(
                                s.isPlaying
                                    ? Icons.pause_rounded
                                    : Icons.play_arrow_rounded,
                                color: fg,
                                size: 25,
                              ),
                              onPressed: MiniAudioPlayerService.instance.togglePlayPause,
                            ),
                            IconButton(
                              visualDensity: VisualDensity.compact,
                              padding: EdgeInsets.zero,
                              constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
                              icon: Icon(Icons.fast_forward_rounded, color: fg, size: 20),
                              onPressed: s.canGoNext
                                  ? () => MiniAudioPlayerService.instance.playNext()
                                  : null,
                            ),
                            const SizedBox(width: 6),
                            ClipRRect(
                              borderRadius: BorderRadius.circular(8),
                              child: SizedBox(
                                width: 38,
                                height: 38,
                                child: s.coverBytes != null
                                    ? Image.memory(
                                        s.coverBytes!,
                                        fit: BoxFit.cover,
                                        cacheWidth: 96,
                                        gaplessPlayback: true,
                                      )
                                    : Container(
                                        color: const Color(0xFF4F8EF7)
                                            .withValues(alpha: 0.18),
                                        child: const Icon(
                                          Icons.music_note_rounded,
                                          size: 20,
                                          color: Color(0xFF4F8EF7),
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
                                  Text(
                                    s.title,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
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
                            IconButton(
                              visualDensity: VisualDensity.compact,
                              tooltip: '停止并关闭',
                              icon: Icon(Icons.close_rounded, color: subFg, size: 20),
                              onPressed: () {
                                MiniAudioPlayerService.instance.stopAndDispose();
                              },
                            ),
                            const SizedBox(width: 4),
                          ],
                        ),
                        Positioned(
                          left: 22,
                          right: 22,
                          bottom: 2,
                          child: ClipRRect(
                            borderRadius: BorderRadius.circular(2),
                            child: LinearProgressIndicator(
                              value: progress,
                              minHeight: 2.2,
                              backgroundColor: fg.withValues(alpha: 0.10),
                              valueColor: const AlwaysStoppedAnimation<Color>(
                                Color(0xFF4F8EF7),
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}
