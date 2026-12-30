import 'dart:async';

import 'package:flutter/material.dart';

import '../l10n/l10n.dart';
import '../models/comic_settings.dart';

/// 漫画阅读器底部弹窗：阅读辅助（音量键翻页、护眼暖色遮罩）与书签管理。
Future<void> showComicBookmarksAndComfortSheet(
  BuildContext context, {
  required bool initialVolumeKeyPageTurn,
  required double initialEyeCareOpacity,
  required List<int> bookmarks,
  required int currentPage,
  required ValueChanged<bool> onVolumeKeyPageTurnChanged,
  required ValueChanged<double> onEyeCareOpacityChanged,
  required ValueChanged<double> onEyeCareOpacityChangeEnd,
  required Future<void> Function() onToggleBookmarkCurrentPage,
  required Future<void> Function(int page) onRemoveBookmark,
  required ValueChanged<int> onJumpToPage,
}) {
  var volumeKeyPageTurn = initialVolumeKeyPageTurn;
  var eyeCareOpacity = initialEyeCareOpacity;

  return showModalBottomSheet<void>(
    context: context,
    backgroundColor: const Color(0xFF181A24),
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
    ),
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setModal) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(18, 16, 18, 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                '阅读辅助与书签',
                style: TextStyle(
                  color: Colors.white,
                  fontSize: 16,
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(height: 8),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('音量键翻页', style: TextStyle(color: Colors.white)),
                subtitle: const Text(
                  '音量+ 上一页，音量- 下一页',
                  style: TextStyle(color: Colors.white60, fontSize: 12),
                ),
                value: volumeKeyPageTurn,
                onChanged: (v) {
                  volumeKeyPageTurn = v;
                  setModal(() {});
                  onVolumeKeyPageTurnChanged(v);
                },
              ),
              Row(
                children: [
                  const Text('护眼暖色遮罩', style: TextStyle(color: Colors.white)),
                  const Spacer(),
                  Text(
                    '${(eyeCareOpacity / 0.45 * 100).round()}%',
                    style: const TextStyle(color: Colors.white70, fontSize: 12),
                  ),
                ],
              ),
              Slider(
                value: eyeCareOpacity,
                min: 0.0,
                max: 0.45,
                onChanged: (v) {
                  eyeCareOpacity = v;
                  setModal(() {});
                  onEyeCareOpacityChanged(v);
                },
                onChangeEnd: onEyeCareOpacityChangeEnd,
              ),
              const Divider(color: Colors.white12),
              Row(
                children: [
                  const Text(
                    '书签列表',
                    style: TextStyle(color: Colors.white, fontWeight: FontWeight.w600),
                  ),
                  const Spacer(),
                  TextButton.icon(
                    onPressed: () async {
                      await onToggleBookmarkCurrentPage();
                      setModal(() {});
                    },
                    icon: Icon(
                      bookmarks.contains(currentPage)
                          ? Icons.bookmark_remove_outlined
                          : Icons.bookmark_add_outlined,
                      size: 18,
                    ),
                    label: Text(
                      bookmarks.contains(currentPage) ? '移除当前页' : '添加当前页',
                    ),
                  ),
                ],
              ),
              if (bookmarks.isEmpty)
                const Padding(
                  padding: EdgeInsets.symmetric(vertical: 12),
                  child: Text('暂无书签', style: TextStyle(color: Colors.white54)),
                )
              else
                ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 180),
                  child: ListView.builder(
                    shrinkWrap: true,
                    itemCount: bookmarks.length,
                    itemBuilder: (_, i) {
                      final page = bookmarks[i];
                      return ListTile(
                        dense: true,
                        leading: const Icon(
                          Icons.bookmark_rounded,
                          color: Color(0xFFFFC857),
                          size: 18,
                        ),
                        title: Text(
                          '第 ${page + 1} 页',
                          style: const TextStyle(color: Colors.white),
                        ),
                        trailing: IconButton(
                          icon: const Icon(
                            Icons.delete_outline,
                            color: Colors.white54,
                            size: 18,
                          ),
                          onPressed: () async {
                            await onRemoveBookmark(page);
                            setModal(() {});
                          },
                        ),
                        onTap: () {
                          Navigator.pop(ctx);
                          onJumpToPage(page);
                        },
                      );
                    },
                  ),
                ),
            ],
          ),
        ),
      ),
    ),
  );
}

/// 漫画阅读器底部弹窗：阅读引擎、缩放算法、锐化滤镜、自动降分辨率与幻灯片间隔设置。
Future<void> showComicReaderSettingsSheet(
  BuildContext context, {
  required ComicSettings initialSettings,
  required Future<void> Function(ComicSettings next) onUpdateSettings,
}) {
  var settings = initialSettings;

  Future<void> apply(ComicSettings next, StateSetter setSheetState) async {
    settings = next;
    await onUpdateSettings(next);
    setSheetState(() {});
  }

  return showModalBottomSheet<void>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setSheetState) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          padding: const EdgeInsets.all(16),
          children: [
            Text(
              context.l10n.readerSettingsTitle,
              style: Theme.of(context).textTheme.titleMedium,
            ),
            const SizedBox(height: 12),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(context.l10n.rememberComicPosTitle),
              subtitle: Text(context.l10n.rememberComicPosSub),
              value: settings.rememberComicPosition,
              onChanged: (v) =>
                  apply(settings.copyWith(rememberComicPosition: v), setSheetState),
            ),
            Text(
              '${context.l10n.verticalEngineTitle}: ${settings.verticalEngine.l10nLabel(context.l10n)}',
            ),
            const SizedBox(height: 6),
            Wrap(
              spacing: 8,
              children: ComicVerticalEngine.values.map((eng) {
                return ChoiceChip(
                  label: Text(eng.l10nLabel(context.l10n)),
                  selected: settings.verticalEngine == eng,
                  onSelected: (_) =>
                      apply(settings.copyWith(verticalEngine: eng), setSheetState),
                );
              }).toList(),
            ),
            const SizedBox(height: 12),
            Text(context.l10n.scaleAlgoLabel(settings.scaleAlgorithm.label)),
            const SizedBox(height: 6),
            Wrap(
              spacing: 8,
              children: ComicScaleAlgorithm.values.map((alg) {
                return ChoiceChip(
                  label: Text(alg.label),
                  selected: settings.scaleAlgorithm == alg,
                  onSelected: (_) =>
                      apply(settings.copyWith(scaleAlgorithm: alg), setSheetState),
                );
              }).toList(),
            ),
            const SizedBox(height: 16),
            Text(context.l10n.verticalDividerLabel(settings.verticalDividerPx)),
            Slider(
              value: settings.verticalDividerPx.toDouble(),
              min: 1,
              max: 10,
              divisions: 9,
              label: '${settings.verticalDividerPx} px',
              onChanged: (v) => apply(
                settings.copyWith(verticalDividerPx: v.round()),
                setSheetState,
              ),
            ),
            const SizedBox(height: 8),
            Text(context.l10n.slideshowIntervalLabel(settings.slideshowSeconds)),
            Slider(
              value: settings.slideshowSeconds.toDouble(),
              min: 1,
              max: 60,
              divisions: 59,
              label: context.l10n.unitSec(settings.slideshowSeconds),
              onChanged: (v) => apply(
                settings.copyWith(slideshowSeconds: v.round()),
                setSheetState,
              ),
            ),
            const Divider(),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(context.l10n.sharpenFilterTitle),
              value: settings.sharpenEnabled,
              onChanged: (v) =>
                  apply(settings.copyWith(sharpenEnabled: v), setSheetState),
            ),
            if (settings.sharpenEnabled) ...[
              Wrap(
                spacing: 8,
                children: ComicSharpenFilter.values.map((f) {
                  return ChoiceChip(
                    label: Text(f.l10nLabel(context.l10n)),
                    selected: settings.sharpenFilter == f,
                    onSelected: (_) =>
                        apply(settings.copyWith(sharpenFilter: f), setSheetState),
                  );
                }).toList(),
              ),
              const SizedBox(height: 8),
              Text(
                context.l10n.sharpenStrengthLabel(
                  settings.sharpenStrength.toStringAsFixed(1),
                ),
              ),
              Slider(
                value: settings.sharpenStrength,
                min: 0.1,
                max: 2.0,
                divisions: 19,
                label: settings.sharpenStrength.toStringAsFixed(1),
                onChanged: (v) =>
                    apply(settings.copyWith(sharpenStrength: v), setSheetState),
              ),
            ],
            const Divider(),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(context.l10n.autoDownscaleTitle),
              subtitle: Text(context.l10n.autoDownscaleSub),
              value: settings.autoDownscale,
              onChanged: (v) =>
                  apply(settings.copyWith(autoDownscale: v), setSheetState),
            ),
            if (settings.autoDownscale) ...[
              Text('${context.l10n.downscaleTargetRes}: ${settings.downscaleShortEdge}p'),
              const SizedBox(height: 6),
              Wrap(
                spacing: 8,
                children: ComicSettings.downscaleShortEdgeOptions.map((px) {
                  return ChoiceChip(
                    label: Text('${px}p'),
                    selected: settings.downscaleShortEdge == px,
                    onSelected: (_) => apply(
                      settings.copyWith(downscaleShortEdge: px),
                      setSheetState,
                    ),
                  );
                }).toList(),
              ),
              const SizedBox(height: 10),
              Text(
                '${context.l10n.downscaleAlgoTitle}: ${settings.downscaleAlgorithm.l10nLabel(context.l10n)}',
              ),
              const SizedBox(height: 6),
              Wrap(
                spacing: 8,
                runSpacing: 6,
                children: ComicDownscaleAlgorithm.values.map((alg) {
                  return ChoiceChip(
                    label: Text(alg.l10nLabel(context.l10n)),
                    selected: settings.downscaleAlgorithm == alg,
                    onSelected: (_) => apply(
                      settings.copyWith(downscaleAlgorithm: alg),
                      setSheetState,
                    ),
                  );
                }).toList(),
              ),
              const SizedBox(height: 10),
              Text(
                '${context.l10n.downscaleFormatTitle}: ${settings.downscaleFormat.l10nLabel(context.l10n)}',
              ),
              const SizedBox(height: 6),
              Wrap(
                spacing: 8,
                runSpacing: 6,
                children: ComicDownscaleFormat.values.map((fmt) {
                  return ChoiceChip(
                    label: Text(fmt.name.toUpperCase()),
                    selected: settings.downscaleFormat == fmt,
                    onSelected: (_) => apply(
                      settings.copyWith(downscaleFormat: fmt),
                      setSheetState,
                    ),
                  );
                }).toList(),
              ),
              const SizedBox(height: 10),
              Text(
                settings.downscaleFormat == ComicDownscaleFormat.png
                    ? context.l10n.downscaleQualityPngHint(settings.downscaleQuality)
                    : context.l10n.downscaleQualityLabel(settings.downscaleQuality),
              ),
              Slider(
                value: settings.downscaleQuality.toDouble(),
                min: 30,
                max: 100,
                divisions: 14,
                label: '${settings.downscaleQuality}',
                onChanged: (v) => apply(
                  settings.copyWith(downscaleQuality: v.round()),
                  setSheetState,
                ),
              ),
              const SizedBox(height: 4),
              Text(context.l10n.downscaleConcurrencyLabel(settings.downscaleConcurrency)),
              Slider(
                value: settings.downscaleConcurrency.toDouble(),
                min: 1,
                max: 6,
                divisions: 5,
                label: context.l10n.unitWorkers(settings.downscaleConcurrency),
                onChanged: (v) => apply(
                  settings.copyWith(downscaleConcurrency: v.round()),
                  setSheetState,
                ),
              ),
            ],
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(context.l10n.downscaleDebugTitle),
              subtitle: Text(context.l10n.downscaleDebugSub),
              value: settings.downscaleDebug,
              onChanged: (v) =>
                  apply(settings.copyWith(downscaleDebug: v), setSheetState),
            ),
          ],
        ),
      ),
    ),
  );
}
