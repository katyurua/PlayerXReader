import 'dart:io';

import 'package:flutter/material.dart';
import 'package:media_kit/media_kit.dart';
import '../l10n/l10n_ext.dart';
import '../models/browser_item.dart';
import '../models/playback_settings.dart';
import '../models/smb_server.dart';
import '../services/remote_server_repository.dart';
import '../services/app_logger.dart';
import '../services/media_history_service.dart';

part 'external_subtitle_picker_sheet.dart';

/// 格式化播放倍速标签（整数省略 `.0`，如 `1x`、`2x`、`0.75x`）。
String formatPlaybackSpeed(double speed) {
  if (speed == speed.roundToDouble()) return '${speed.toInt()}x';
  return '${speed}x';
}

/// 弹出紧凑网格布局的播放速度选择面板。
///
/// 支持 `0.5x` ~ `8x` 共 11 档倍速；选定后通过 [onSelectSpeed] 回调通知播放器更新速率与锁定状态。
Future<void> showPlayerSpeedSheet({
  required BuildContext context,
  required double currentSpeed,
  required ValueChanged<double> onSelectSpeed,
}) {
  const speeds = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0, 2.5, 3.0, 4.0, 6.0, 8.0];
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: false,
    backgroundColor: const Color(0xFF141923),
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(14)),
    ),
    constraints: const BoxConstraints(maxWidth: 520),
    builder: (ctx) => SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 10, 14, 14),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Text(
                  '播放速度',
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                    color: Colors.white,
                  ),
                ),
                const SizedBox(width: 8),
                const Text(
                  '≥2.5x 自动跳帧优化',
                  style: TextStyle(fontSize: 11, color: Colors.white54),
                ),
                const Spacer(),
                IconButton(
                  onPressed: () => Navigator.pop(ctx),
                  icon: const Icon(Icons.close_rounded, size: 18, color: Colors.white70),
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints.tightFor(width: 28, height: 28),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: speeds.map((s) {
                final selected = (currentSpeed - s).abs() < 0.01;
                return InkWell(
                  borderRadius: BorderRadius.circular(8),
                  onTap: () {
                    onSelectSpeed(s);
                    Navigator.pop(ctx);
                  },
                  child: Container(
                    width: 72,
                    padding: const EdgeInsets.symmetric(vertical: 8),
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      color: selected
                          ? const Color(0xFF4F8EF7).withValues(alpha: 0.22)
                          : Colors.white.withValues(alpha: 0.06),
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(
                        color: selected ? const Color(0xFF4F8EF7) : Colors.white12,
                      ),
                    ),
                    child: Text(
                      formatPlaybackSpeed(s),
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                        color: selected ? const Color(0xFF8AB4FF) : Colors.white,
                      ),
                    ),
                  ),
                );
              }).toList(),
            ),
          ],
        ),
      ),
    ),
  );
}

String _formatTrackLabel(
  BuildContext ctx,
  String? title,
  String? language,
  String id,
) {
  final t = title?.trim();
  final l = language?.trim();
  if ((t == null || t.isEmpty) && (l == null || l.isEmpty)) {
    if (id == 'auto') return ctx.l10n.autoOption;
    if (id == 'no') return ctx.l10n.offOption;
    return id.isEmpty ? ctx.l10n.unknownTrack : ctx.l10n.trackNumber(id);
  }
  final parts = <String>[];
  if (t != null && t.isNotEmpty) parts.add(t);
  if (l != null && l.isNotEmpty && l != t) parts.add(l);
  if (id.isNotEmpty && id != 'auto' && id != 'no') {
    return '${parts.join(' · ')} (#$id)';
  }
  return parts.join(' · ');
}

Widget _buildCompactTrackRow({
  required String label,
  required bool selected,
  required VoidCallback onTap,
}) {
  return InkWell(
    onTap: onTap,
    child: Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
      decoration: BoxDecoration(
        color: selected
            ? const Color(0xFF4F8EF7).withValues(alpha: 0.16)
            : Colors.transparent,
        border: const Border(
          bottom: BorderSide(color: Colors.white10, width: 0.5),
        ),
      ),
      child: Row(
        children: [
          Expanded(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 12.5,
                height: 1.2,
                color: selected
                    ? const Color(0xFF8AB4FF)
                    : Colors.white.withValues(alpha: 0.9),
                fontWeight: selected ? FontWeight.w600 : FontWeight.normal,
              ),
            ),
          ),
          if (selected)
            const Padding(
              padding: EdgeInsets.only(left: 6),
              child: Icon(Icons.check_rounded, size: 16, color: Color(0xFF4F8EF7)),
            ),
        ],
      ),
    ),
  );
}

/// 弹出左右分栏的高密度音轨与字幕选择面板。
///
/// - 左侧为音轨列表，右侧为字幕列表，各自独立滚动；
/// - 横屏下占屏幕高度约 82%~86%，可在同一次弹窗内连续切换音轨和字幕；
/// - 选中后实时生效并通过 [MediaHistoryService] 持久化记忆，下次打开自动恢复。
Future<void> showPlayerTracksSheet({
  required BuildContext context,
  required Player player,
  required BrowserItem currentItem,
  List<BrowserItem> externalSubtitles = const [],
  String? activeExternalSubKey,
  Future<void> Function(BrowserItem sub)? onSelectExternalSubtitle,
  Future<BrowserItem?> Function()? onPickExternalSubtitle,
  NightAudioMode nightAudioMode = NightAudioMode.off,
  Future<void> Function(NightAudioMode mode)? onNightAudioModeChanged,
}) {
  final tracks = player.state.tracks;
  final screenSize = MediaQuery.of(context).size;
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: false,
    backgroundColor: const Color(0xFF141923),
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(14)),
    ),
    constraints: BoxConstraints(
      maxHeight: screenSize.height * 0.86,
      maxWidth: 780,
    ),
    builder: (ctx) {
      var currentAudio = player.state.track.audio;
      var currentSub = player.state.track.subtitle;
      final extSubs = List<BrowserItem>.from(externalSubtitles);
      var activeExtKey = activeExternalSubKey;
      var currentNightMode = nightAudioMode;
      return StatefulBuilder(
        builder: (ctx, setSheetState) {
          return SafeArea(
            top: false,
            child: SizedBox(
              height: screenSize.height * 0.82,
              child: Column(
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(12, 4, 8, 4),
                    child: Row(
                      children: [
                        const Text(
                          '音轨与字幕',
                          style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w600,
                            color: Colors.white,
                          ),
                        ),
                        const Spacer(),
                        IconButton(
                          onPressed: () => Navigator.pop(ctx),
                          icon: const Icon(Icons.close_rounded,
                              size: 18, color: Colors.white70),
                          padding: EdgeInsets.zero,
                          constraints:
                              const BoxConstraints.tightFor(width: 30, height: 30),
                          tooltip: '关闭',
                        ),
                      ],
                    ),
                  ),
                  const Divider(height: 1, color: Colors.white12),
                  if (onNightAudioModeChanged != null) ...[
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.symmetric(
                          horizontal: 12, vertical: 6),
                      color: Colors.white.withValues(alpha: 0.03),
                      child: Row(
                        children: [
                          const Icon(Icons.bedtime_rounded,
                              size: 15, color: Color(0xFF4F8EF7)),
                          const SizedBox(width: 6),
                          const Text(
                            '夜间声音模式',
                            style: TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w500,
                              color: Colors.white70,
                            ),
                          ),
                          const Spacer(),
                          for (final option in const [
                            (mode: NightAudioMode.off, label: '关闭'),
                            (mode: NightAudioMode.mild, label: '柔和'),
                            (mode: NightAudioMode.strong, label: '强力'),
                            (mode: NightAudioMode.test, label: '测试'),
                          ])
                            Padding(
                              padding: const EdgeInsets.only(left: 6),
                              child: InkWell(
                                borderRadius: BorderRadius.circular(14),
                                onTap: () {
                                  if (currentNightMode == option.mode) return;
                                  setSheetState(
                                      () => currentNightMode = option.mode);
                                  onNightAudioModeChanged(option.mode);
                                },
                                child: Container(
                                  padding: const EdgeInsets.symmetric(
                                      horizontal: 10, vertical: 4),
                                  decoration: BoxDecoration(
                                    color: currentNightMode == option.mode
                                        ? const Color(0xFF4F8EF7)
                                        : Colors.white.withValues(alpha: 0.08),
                                    borderRadius: BorderRadius.circular(14),
                                  ),
                                  child: Text(
                                    option.label,
                                    style: TextStyle(
                                      fontSize: 11.5,
                                      fontWeight:
                                          currentNightMode == option.mode
                                              ? FontWeight.w600
                                              : FontWeight.w400,
                                      color: currentNightMode == option.mode
                                          ? Colors.white
                                          : Colors.white70,
                                    ),
                                  ),
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                    const Divider(height: 1, color: Colors.white12),
                  ],
                  Expanded(
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Expanded(
                          child: Column(
                            children: [
                              Container(
                                width: double.infinity,
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 10, vertical: 6),
                                color: Colors.white.withValues(alpha: 0.04),
                                child: Row(
                                  children: [
                                    const Icon(Icons.audiotrack_rounded,
                                        size: 14, color: Color(0xFF4F8EF7)),
                                    const SizedBox(width: 5),
                                    Text(
                                      ctx.l10n.audioTracksHeader(tracks.audio.length),
                                      style: const TextStyle(
                                        fontSize: 12,
                                        fontWeight: FontWeight.w600,
                                        color: Colors.white70,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              const Divider(height: 1, color: Colors.white12),
                              Expanded(
                                child: ListView.builder(
                                  padding: EdgeInsets.zero,
                                  itemCount: tracks.audio.length,
                                  itemBuilder: (_, i) {
                                    final a = tracks.audio[i];
                                    return _buildCompactTrackRow(
                                      label: _formatTrackLabel(
                                        ctx,
                                          a.title, a.language, a.id),
                                      selected: currentAudio == a,
                                      onTap: () {
                                        player.setAudioTrack(a);
                                        setSheetState(() => currentAudio = a);
                                        MediaHistoryService.instance.saveAudioTrack(
                                          currentItem.cacheKey,
                                          id: a.id,
                                          language: a.language,
                                          title: a.title,
                                        );
                                        AppLogger.instance.log(
                                          'PLAYER',
                                          '记住音轨选择: ${currentItem.name} -> id=${a.id}, lang=${a.language}, title=${a.title}',
                                        );
                                      },
                                    );
                                  },
                                ),
                              ),
                            ],
                          ),
                        ),
                        const VerticalDivider(width: 1, color: Colors.white12),
                        Expanded(
                          child: Column(
                            children: [
                              Container(
                                width: double.infinity,
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 10, vertical: 6),
                                color: Colors.white.withValues(alpha: 0.04),
                                child: Row(
                                  children: [
                                    const Icon(Icons.subtitles_rounded,
                                        size: 14, color: Color(0xFF4F8EF7)),
                                    const SizedBox(width: 5),
                                    Expanded(
                                      child: Text(
                                        ctx.l10n.subtitlesHeader(tracks.subtitle.length + extSubs.length),
                                        style: const TextStyle(
                                          fontSize: 12,
                                          fontWeight: FontWeight.w600,
                                          color: Colors.white70,
                                        ),
                                      ),
                                    ),
                                    if (onPickExternalSubtitle != null)
                                      InkWell(
                                        borderRadius: BorderRadius.circular(6),
                                        onTap: () async {
                                          final picked =
                                              await onPickExternalSubtitle();
                                          if (picked == null) return;
                                          setSheetState(() {
                                            if (!extSubs.any((e) =>
                                                e.cacheKey == picked.cacheKey)) {
                                              extSubs.add(picked);
                                            }
                                            activeExtKey = picked.cacheKey;
                                          });
                                          await onSelectExternalSubtitle
                                              ?.call(picked);
                                        },
                                        child: const Padding(
                                          padding: EdgeInsets.symmetric(
                                              horizontal: 6, vertical: 2),
                                          child: Row(
                                            mainAxisSize: MainAxisSize.min,
                                            children: [
                                              Icon(
                                                Icons.folder_open_rounded,
                                                size: 13,
                                                color: Color(0xFF4F8EF7),
                                              ),
                                              SizedBox(width: 3),
                                              Text(
                                                '加载外挂',
                                                style: TextStyle(
                                                  fontSize: 11,
                                                  color: Color(0xFF4F8EF7),
                                                  fontWeight: FontWeight.w600,
                                                ),
                                              ),
                                            ],
                                          ),
                                        ),
                                      ),
                                  ],
                                ),
                              ),
                              const Divider(height: 1, color: Colors.white12),
                              Expanded(
                                child: ListView(
                                  padding: EdgeInsets.zero,
                                  children: [
                                    if (extSubs.isNotEmpty) ...[
                                      Container(
                                        padding: const EdgeInsets.symmetric(
                                            horizontal: 10, vertical: 4),
                                        color:
                                            Colors.white.withValues(alpha: 0.03),
                                        child: const Text(
                                          '外挂字幕',
                                          style: TextStyle(
                                            fontSize: 11,
                                            color: Colors.white54,
                                            fontWeight: FontWeight.w600,
                                          ),
                                        ),
                                      ),
                                      ...extSubs.map(
                                        (ext) => _buildCompactTrackRow(
                                          label: ext.name,
                                          selected:
                                              activeExtKey == ext.cacheKey,
                                          onTap: () async {
                                            setSheetState(() {
                                              activeExtKey = ext.cacheKey;
                                            });
                                            await onSelectExternalSubtitle
                                                ?.call(ext);
                                          },
                                        ),
                                      ),
                                      const Divider(
                                          height: 1, color: Colors.white12),
                                    ],
                                    ...tracks.subtitle.map(
                                      (s) => _buildCompactTrackRow(
                                        label: _formatTrackLabel(
                                          ctx,
                                            s.title, s.language, s.id),
                                        selected: activeExtKey == null &&
                                            currentSub == s,
                                        onTap: () {
                                          player.setSubtitleTrack(s);
                                          setSheetState(() {
                                            activeExtKey = null;
                                            currentSub = s;
                                          });
                                          MediaHistoryService.instance
                                              .saveSubtitleTrack(
                                            currentItem.cacheKey,
                                            id: s.id,
                                            language: s.language,
                                            title: s.title,
                                          );
                                          AppLogger.instance.log(
                                            'PLAYER',
                                            '记住字幕选择: ${currentItem.name} -> id=${s.id}, lang=${s.language}, title=${s.title}',
                                          );
                                        },
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      );
    },
  );
}


