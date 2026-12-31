import 'package:flutter/material.dart';

import '../l10n/l10n_ext.dart';
import '../models/browser_item.dart';

/// 视频播放器选集快速切换弹窗（低耦合独立组件）。
class EpisodePickerSheet {
  EpisodePickerSheet._();

  static Future<int?> show(
    BuildContext context, {
    required List<BrowserItem> playlist,
    required int currentIndex,
  }) async {
    if (playlist.isEmpty) return null;
    final initialOffset = (currentIndex * 52.0 - 80.0).clamp(0.0, double.infinity);
    final scrollCtrl = ScrollController(initialScrollOffset: initialOffset);

    try {
      return await showModalBottomSheet<int>(
        context: context,
        isScrollControlled: true,
        showDragHandle: false,
        backgroundColor: const Color(0xFF181A24),
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
        ),
        builder: (ctx) => SafeArea(
          top: false,
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: MediaQuery.of(ctx).size.height * 0.96,
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(18, 10, 18, 8),
                  child: Row(
                    children: [
                      Text(
                        ctx.l10n.episodePickerTitle,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 16,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const Spacer(),
                      Text(
                        '${currentIndex + 1} / ${playlist.length}',
                        style: TextStyle(
                          color: Colors.white.withValues(alpha: 0.65),
                          fontSize: 13,
                        ),
                      ),
                    ],
                  ),
                ),
                const Divider(height: 1, color: Colors.white12),
                Flexible(
                  child: ListView.builder(
                    controller: scrollCtrl,
                    shrinkWrap: true,
                    itemExtent: 52,
                    itemCount: playlist.length,
                    itemBuilder: (_, i) {
                      final it = playlist[i];
                      final active = i == currentIndex;
                      return InkWell(
                        onTap: () => Navigator.pop(ctx, active ? null : i),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 16),
                          child: Row(
                            children: [
                              Container(
                                width: 32,
                                height: 24,
                                alignment: Alignment.center,
                                decoration: BoxDecoration(
                                  color: active
                                      ? const Color(0xFF4F8EF7)
                                      : Colors.white.withValues(alpha: 0.1),
                                  borderRadius: BorderRadius.circular(6),
                                ),
                                child: Text(
                                  '${i + 1}',
                                  style: TextStyle(
                                    color: active ? Colors.white : Colors.white70,
                                    fontSize: 12,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 12),
                              Expanded(
                                child: Text(
                                  it.name,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    color: active
                                        ? const Color(0xFF4F8EF7)
                                        : Colors.white,
                                    fontSize: 14,
                                    fontWeight: active
                                        ? FontWeight.w700
                                        : FontWeight.normal,
                                  ),
                                ),
                              ),
                              if (active) ...[
                                const SizedBox(width: 8),
                                const Icon(
                                  Icons.play_arrow_rounded,
                                  color: Color(0xFF4F8EF7),
                                  size: 20,
                                ),
                              ],
                            ],
                          ),
                        ),
                      );
                    },
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    } finally {
      scrollCtrl.dispose();
    }
  }
}
