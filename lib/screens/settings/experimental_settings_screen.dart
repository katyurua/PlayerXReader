import 'package:flutter/material.dart';

import '../../l10n/l10n_ext.dart';
import '../../models/browser_settings.dart';
import '../../models/comic_settings.dart';
import '../../models/playback_settings.dart';
import '../../services/video_engine_service.dart';
import '../../services/comic_downscale_service.dart';
import '../../services/netease_lyric_service.dart';
import '../../services/thumbnail_service.dart';

/// 应用内部调优设置。SMB 传输与 FFmpeg AVIO 已是正式默认链路，
/// 此处仅保留缓存尺寸、缩略图调度及漫画实验功能的可调参数。
class ExperimentalSettingsScreen extends StatefulWidget {
  const ExperimentalSettingsScreen({super.key});

  @override
  State<ExperimentalSettingsScreen> createState() =>
      _ExperimentalSettingsScreenState();
}

class _ExperimentalSettingsScreenState
    extends State<ExperimentalSettingsScreen> {
  BrowserSettings _browser = const BrowserSettings();
  ComicSettings _comic = const ComicSettings();
  bool _loading = true;
  int _lyricCacheCount = 0;
  int _lyricCacheBytes = 0;

  @override
  void initState() {
    super.initState();
    _loadAll();
  }

  Future<void> _loadAll() async {
    final results = await Future.wait([
      BrowserSettings.load(forceRefresh: true),
      ComicSettings.load(),
      NeteaseLyricService.instance.getCacheStats(),
    ]);
    if (!mounted) return;
    final stats = results[2] as ({int fileCount, int totalBytes});
    setState(() {
      _browser = results[0] as BrowserSettings;
      _comic = results[1] as ComicSettings;
      _lyricCacheCount = stats.fileCount;
      _lyricCacheBytes = stats.totalBytes;
      _loading = false;
    });
  }

  Future<void> _updateBrowser(BrowserSettings next) async {
    setState(() => _browser = next);
    ThumbnailService.instance.syncExpOptions(next);
    await next.save();
  }

  Future<void> _updateComic(ComicSettings next) async {
    setState(() => _comic = next);
    ComicDownscaleService.instance.syncConfig(next);
    await next.save();
  }

  Future<void> _pickInt({
    required String title,
    required List<int> options,
    required int current,
    required String unit,
    required ValueChanged<int> onSelected,
  }) async {
    final chosen = await showModalBottomSheet<int>(
      context: context,
      builder: (ctx) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            Padding(
              padding: const EdgeInsets.all(16),
              child: Text(title, style: Theme.of(context).textTheme.titleMedium),
            ),
            const Divider(height: 1),
            ...options.map(
              (v) => ListTile(
                title: Text('$v $unit'),
                trailing: v == current
                    ? Icon(Icons.check,
                        color: Theme.of(context).colorScheme.primary)
                    : null,
                onTap: () => Navigator.pop(ctx, v),
              ),
            ),
          ],
        ),
      ),
    );
    if (chosen != null) onSelected(chosen);
  }

  Future<void> _onSelectVideoEngineCore(VideoEngineCore core) async {
    final svc = VideoEngineService.instance;
    if (core == svc.selectedCore && !svc.needsRestart) return;

    await svc.selectCore(core);
    if (!mounted) return;
    setState(() {});

    if (core == svc.bootCore) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('已恢复为当前运行核心：${core.label}')),
      );
      return;
    }

    // 强制要求重启：不可点击空白处或返回键关闭
    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => PopScope(
        canPop: false,
        child: AlertDialog(
          title: const Row(
            children: [
              Icon(Icons.restart_alt_rounded, color: Colors.amber),
              SizedBox(width: 8),
              Expanded(child: Text('需要重启应用')),
            ],
          ),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('已选择视频核心：${core.label}'),
              const SizedBox(height: 8),
              const Text(
                '切换视频核心必须冷启动重启 App 后才能生效。请点击下方按钮一键重启。',
                style: TextStyle(fontSize: 13),
              ),
              if (!core.isReadyInBuild) ...[
                const SizedBox(height: 10),
                Container(
                  padding: const EdgeInsets.all(8),
                  decoration: BoxDecoration(
                    color: Colors.amber.withValues(alpha: 0.14),
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(
                      color: Colors.amber.withValues(alpha: 0.45),
                    ),
                  ),
                  child: Text(
                    '提示：该核心当前状态为「${core.statusLabel}」，重启后会保留您的选择，并在原生库/适配层集成前自动安全回退到默认 media_kit。',
                    style: const TextStyle(fontSize: 12, color: Colors.amber),
                  ),
                ),
              ],
            ],
          ),
          actions: [
            TextButton(
              onPressed: () async {
                await svc.revertToBootCore();
                if (ctx.mounted) Navigator.pop(ctx);
                if (mounted) setState(() {});
              },
              child: const Text('取消切换'),
            ),
            FilledButton.icon(
              onPressed: () async {
                final ok = await svc.restartApp();
                if (!ok && ctx.mounted) {
                  Navigator.pop(ctx);
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(content: Text('请手动完全退出并重新打开 App')),
                  );
                }
              },
              icon: const Icon(Icons.restart_alt_rounded),
              label: const Text('立即重启 App'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildVideoEngineSection() {
    final svc = VideoEngineService.instance;
    final selected = svc.selectedCore;
    final boot = svc.bootCore;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _sectionHeader(Icons.memory_rounded, '视频播放核心（需重启）'),
        if (svc.needsRestart)
          Container(
            margin: const EdgeInsets.only(bottom: 8),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            decoration: BoxDecoration(
              color: Colors.amber.withValues(alpha: 0.16),
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: Colors.amber.withValues(alpha: 0.55)),
            ),
            child: Row(
              children: [
                const Icon(Icons.warning_amber_rounded,
                    color: Colors.amber, size: 20),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    '已切换至「${selected.shortLabel}」（当前运行：${boot.shortLabel}），请重启 App 生效。',
                    style: const TextStyle(fontSize: 12),
                  ),
                ),
                const SizedBox(width: 8),
                FilledButton(
                  onPressed: () => svc.restartApp(),
                  style: FilledButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                  ),
                  child: const Text('重启'),
                ),
              ],
            ),
          ),
        Card(
          child: Column(
            children: [
              for (int i = 0; i < VideoEngineCore.values.length; i++) ...[
                if (i > 0) const Divider(height: 1),
                Builder(
                  builder: (ctx) {
                    final core = VideoEngineCore.values[i];
                    final isSelected = core == selected;
                    final statusColor = core.isReadyInBuild
                        ? const Color(0xFF4CAF50)
                        : Colors.amber;
                    return ListTile(
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 14,
                        vertical: 4,
                      ),
                      leading: Icon(
                        isSelected
                            ? Icons.radio_button_checked_rounded
                            : Icons.radio_button_off_rounded,
                        color: isSelected
                            ? Theme.of(ctx).colorScheme.primary
                            : null,
                      ),
                      title: Wrap(
                        spacing: 6,
                        runSpacing: 4,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          Text(
                            core.label,
                            style: const TextStyle(
                              fontSize: 14,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          if (core.isDefault)
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 6,
                                vertical: 1.5,
                              ),
                              decoration: BoxDecoration(
                                color: Theme.of(ctx)
                                    .colorScheme
                                    .primary
                                    .withValues(alpha: 0.16),
                                borderRadius: BorderRadius.circular(4),
                              ),
                              child: Text(
                                '默认',
                                style: TextStyle(
                                  fontSize: 10,
                                  fontWeight: FontWeight.w700,
                                  color: Theme.of(ctx).colorScheme.primary,
                                ),
                              ),
                            ),
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 1.5,
                            ),
                            decoration: BoxDecoration(
                              color: statusColor.withValues(alpha: 0.15),
                              borderRadius: BorderRadius.circular(4),
                            ),
                            child: Text(
                              core.statusLabel,
                              style: TextStyle(
                                fontSize: 10,
                                fontWeight: FontWeight.w600,
                                color: statusColor,
                              ),
                            ),
                          ),
                        ],
                      ),
                      subtitle: Padding(
                        padding: const EdgeInsets.only(top: 4),
                        child: Text(
                          core.description,
                          style: const TextStyle(fontSize: 12),
                        ),
                      ),
                      onTap: () => _onSelectVideoEngineCore(core),
                    );
                  },
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }

  Widget _sectionHeader(IconData icon, String title, {bool experimental = true}) {
    return Container(
      margin: const EdgeInsets.only(top: 16, bottom: 8),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: Colors.amber.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: Colors.amber.withValues(alpha: 0.45)),
      ),
      child: Row(
        children: [
          Icon(icon, size: 18, color: Colors.amber),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              title,
              style: const TextStyle(
                color: Colors.amber,
                fontWeight: FontWeight.w700,
                fontSize: 13,
              ),
            ),
          ),
          if (experimental)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
              decoration: BoxDecoration(
                color: Colors.amber,
                borderRadius: BorderRadius.circular(4),
              ),
              child: Text(
                context.l10n.experimentalBadge,
                style: const TextStyle(
                  color: Colors.black,
                  fontSize: 10,
                  fontWeight: FontWeight.w800,
                ),
              ),
            ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    return Scaffold(
      appBar: AppBar(title: Text(l.experimentalMenuTitle)),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
              children: [
                _buildVideoEngineSection(),

                // 分区 1：仍属实验项的本地/WebDAV 缩略图调度
                _sectionHeader(Icons.movie_filter_rounded, l.expCatVideoPreview),
                Card(
                  child: Column(
                    children: [
                      SwitchListTile(
                        secondary: const Icon(Icons.tune_rounded),
                        title: Text(l.expThumbSlimFfmpegTitle),
                        subtitle: Text(l.expThumbSlimFfmpegSub),
                        value: _browser.expThumbSlimFfmpeg,
                        onChanged: (v) => _updateBrowser(
                          _browser.copyWith(expThumbSlimFfmpeg: v),
                        ),
                      ),
                      const Divider(height: 1),
                      SwitchListTile(
                        secondary: const Icon(Icons.pan_tool_alt_rounded),
                        title: Text(l.expThumbScrollDebounceTitle),
                        subtitle: Text(l.expThumbScrollDebounceSub),
                        value: _browser.expThumbScrollDebounceCancel,
                        onChanged: (v) => _updateBrowser(
                          _browser.copyWith(expThumbScrollDebounceCancel: v),
                        ),
                      ),
                    ],
                  ),
                ),

                // 分区 3：漫画阅读与解压
                _sectionHeader(Icons.menu_book_rounded, l.expCatComicReader),
                Card(
                  child: Column(
                    children: [
                      SwitchListTile(
                        secondary: const Icon(Icons.layers_clear_rounded,
                            color: Colors.amber),
                        title: Text(l.downscaleZeroReencodeTitle),
                        subtitle: Text(l.downscaleZeroReencodeSub),
                        value: _comic.downscaleZeroReencodeNative,
                        onChanged: (v) => _updateComic(
                            _comic.copyWith(downscaleZeroReencodeNative: v)),
                      ),
                      const Divider(height: 1),
                      SwitchListTile(
                        secondary: const Icon(Icons.auto_fix_high_rounded,
                            color: Colors.amber),
                        title: Text(l.expSharpenAccelTitle),
                        subtitle: Text(l.expSharpenAccelSub),
                        value: _comic.expSharpenAccel,
                        onChanged: (v) =>
                            _updateComic(_comic.copyWith(expSharpenAccel: v)),
                      ),
                      if (_comic.expSharpenAccel)
                        ListTile(
                          title: Text(l.expSharpenModeTitle),
                          subtitle: Text(
                            _comic.expSharpenMode == ExpSharpenMode.nativeGpu
                                ? l.expSharpenModeGpu
                                : l.expSharpenModeCpu,
                          ),
                          trailing: const Icon(Icons.chevron_right),
                          onTap: () async {
                            final chosen =
                                await showModalBottomSheet<ExpSharpenMode>(
                              context: context,
                              builder: (ctx) => SafeArea(
                                child: ListView(
                                  shrinkWrap: true,
                                  children: [
                                    ListTile(
                                      title: Text(l.expSharpenModeCpu),
                                      subtitle: Text(l.expSharpenModeCpuSub,
                                          style: const TextStyle(fontSize: 12)),
                                      trailing: _comic.expSharpenMode ==
                                              ExpSharpenMode.nativeCpu
                                          ? const Icon(Icons.check)
                                          : null,
                                      onTap: () => Navigator.pop(
                                          ctx, ExpSharpenMode.nativeCpu),
                                    ),
                                    ListTile(
                                      title: Text(l.expSharpenModeGpu),
                                      subtitle: Text(l.expSharpenModeGpuSub,
                                          style: const TextStyle(fontSize: 12)),
                                      trailing: _comic.expSharpenMode ==
                                              ExpSharpenMode.nativeGpu
                                          ? const Icon(Icons.check)
                                          : null,
                                      onTap: () => Navigator.pop(
                                          ctx, ExpSharpenMode.nativeGpu),
                                    ),
                                  ],
                                ),
                              ),
                            );
                            if (chosen != null) {
                              await _updateComic(
                                  _comic.copyWith(expSharpenMode: chosen));
                            }
                          },
                        ),
                      const Divider(height: 1),
                      SwitchListTile(
                        secondary: const Icon(Icons.gradient_rounded,
                            color: Colors.amber),
                        title: Text(l.expHighOrderAccelTitle),
                        subtitle: Text(l.expHighOrderAccelSub),
                        value: _comic.expHighOrderAccel,
                        onChanged: (v) =>
                            _updateComic(_comic.copyWith(expHighOrderAccel: v)),
                      ),
                      if (_comic.expHighOrderAccel)
                        ListTile(
                          title: Text(l.expHighOrderModeTitle),
                          subtitle: Text(
                            _comic.expHighOrderMode ==
                                    ExpHighOrderMode.nativeMultiStage
                                ? l.expHighOrderModeNativeMulti
                                : l.expHighOrderModeDartOpt,
                          ),
                          trailing: const Icon(Icons.chevron_right),
                          onTap: () async {
                            final chosen =
                                await showModalBottomSheet<ExpHighOrderMode>(
                              context: context,
                              builder: (ctx) => SafeArea(
                                child: ListView(
                                  shrinkWrap: true,
                                  children: [
                                    ListTile(
                                      title: Text(l.expHighOrderModeDartOpt),
                                      subtitle: Text(
                                          l.expHighOrderModeDartOptSub,
                                          style: const TextStyle(fontSize: 12)),
                                      trailing: _comic.expHighOrderMode ==
                                              ExpHighOrderMode.dartOptimized
                                          ? const Icon(Icons.check)
                                          : null,
                                      onTap: () => Navigator.pop(
                                          ctx, ExpHighOrderMode.dartOptimized),
                                    ),
                                    ListTile(
                                      title:
                                          Text(l.expHighOrderModeNativeMulti),
                                      subtitle: Text(
                                          l.expHighOrderModeNativeMultiSub,
                                          style: const TextStyle(fontSize: 12)),
                                      trailing: _comic.expHighOrderMode ==
                                              ExpHighOrderMode.nativeMultiStage
                                          ? const Icon(Icons.check)
                                          : null,
                                      onTap: () => Navigator.pop(ctx,
                                          ExpHighOrderMode.nativeMultiStage),
                                    ),
                                  ],
                                ),
                              ),
                            );
                            if (chosen != null) {
                              await _updateComic(
                                  _comic.copyWith(expHighOrderMode: chosen));
                            }
                          },
                        ),
                      const Divider(height: 1),
                      SwitchListTile(
                        secondary: const Icon(Icons.archive_rounded,
                            color: Colors.amber),
                        title: Text(l.expZipInflateAccelTitle),
                        subtitle: Text(l.expZipInflateAccelSub),
                        value: _comic.expZipInflateAccel,
                        onChanged: (v) => _updateComic(
                            _comic.copyWith(expZipInflateAccel: v)),
                      ),
                      if (_comic.expZipInflateAccel)
                        ListTile(
                          title: Text(l.expZipInflateModeTitle),
                          subtitle: Text(
                            _comic.expZipInflateMode ==
                                    ExpZipInflateMode.androidInflater
                                ? l.expZipInflateModeAndroid
                                : l.expZipInflateModeDartIo,
                          ),
                          trailing: const Icon(Icons.chevron_right),
                          onTap: () async {
                            final chosen =
                                await showModalBottomSheet<ExpZipInflateMode>(
                              context: context,
                              builder: (ctx) => SafeArea(
                                child: ListView(
                                  shrinkWrap: true,
                                  children: [
                                    ListTile(
                                      title: Text(l.expZipInflateModeDartIo),
                                      subtitle: Text(
                                          l.expZipInflateModeDartIoSub,
                                          style: const TextStyle(fontSize: 12)),
                                      trailing: _comic.expZipInflateMode ==
                                              ExpZipInflateMode.dartIoZlib
                                          ? const Icon(Icons.check)
                                          : null,
                                      onTap: () => Navigator.pop(
                                          ctx, ExpZipInflateMode.dartIoZlib),
                                    ),
                                    ListTile(
                                      title: Text(l.expZipInflateModeAndroid),
                                      subtitle: Text(
                                          l.expZipInflateModeAndroidSub,
                                          style: const TextStyle(fontSize: 12)),
                                      trailing: _comic.expZipInflateMode ==
                                              ExpZipInflateMode.androidInflater
                                          ? const Icon(Icons.check)
                                          : null,
                                      onTap: () => Navigator.pop(ctx,
                                          ExpZipInflateMode.androidInflater),
                                    ),
                                  ],
                                ),
                              ),
                            );
                            if (chosen != null) {
                              await _updateComic(
                                  _comic.copyWith(expZipInflateMode: chosen));
                            }
                          },
                        ),
                    ],
                  ),
                ),

                // 分区 4：音频与在线歌词
                _sectionHeader(Icons.lyrics_rounded, l.expCatAudioLyrics),
                Card(
                  child: Column(
                    children: [
                      SwitchListTile(
                        secondary: const Icon(Icons.cloud_download_rounded,
                            color: Colors.amber),
                        title: Text(l.expNeteaseLyricDownloadTitle),
                        subtitle: Text(l.expNeteaseLyricDownloadSub),
                        value: _browser.expNeteaseLyricDownload,
                        onChanged: (v) => _updateBrowser(
                          _browser.copyWith(expNeteaseLyricDownload: v),
                        ),
                      ),
                      const Divider(height: 1),
                      ListTile(
                        leading: const Icon(Icons.delete_sweep_outlined),
                        title: Text(l.expNeteaseLyricClearCacheTitle),
                        subtitle: Text(
                          '${l.expNeteaseLyricClearCacheSub}'
                          '（$_lyricCacheCount 个 · ${(_lyricCacheBytes / 1024).toStringAsFixed(1)} KB）',
                        ),
                        onTap: () async {
                          final n = await NeteaseLyricService.instance
                              .clearAllCache();
                          if (!mounted) return;
                          setState(() {
                            _lyricCacheCount = 0;
                            _lyricCacheBytes = 0;
                          });
                          ScaffoldMessenger.of(context).showSnackBar(
                            SnackBar(
                              content: Text(
                                '${l.expNeteaseLyricCacheCleared}（$n）',
                              ),
                            ),
                          );
                        },
                      ),
                      const Divider(height: 1),
                      SwitchListTile(
                        secondary: const Icon(Icons.library_music_rounded,
                            color: Colors.amber),
                        title: Text(l.expCachedMusicTitle),
                        subtitle: Text(l.expCachedMusicSub),
                        value: _browser.expCachedMusicEnabled,
                        onChanged: (v) => _updateBrowser(
                          _browser.copyWith(expCachedMusicEnabled: v),
                        ),
                      ),
                      if (_browser.expCachedMusicEnabled) ...[
                        const Divider(height: 1),
                        ListTile(
                          leading: const Icon(Icons.graphic_eq_rounded),
                          title: Text(l.expCachedMusicBitrateTitle),
                          subtitle: Text('${_browser.expCachedMusicBitrateKbps} kbps'),
                          trailing: const Icon(Icons.chevron_right),
                          onTap: () => _pickInt(
                            title: l.expCachedMusicBitrateTitle,
                            options: const [64, 96, 128, 160, 192, 256],
                            current: _browser.expCachedMusicBitrateKbps,
                            unit: 'kbps',
                            onSelected: (v) => _updateBrowser(
                              _browser.copyWith(expCachedMusicBitrateKbps: v),
                            ),
                          ),
                        ),
                        const Divider(height: 1),
                        ListTile(
                          leading: const Icon(Icons.bolt_rounded),
                          title: Text(l.expCachedMusicConcurrencyTitle),
                          subtitle: Text('${_browser.expCachedMusicConcurrency}'),
                          trailing: const Icon(Icons.chevron_right),
                          onTap: () => _pickInt(
                            title: l.expCachedMusicConcurrencyTitle,
                            options: const [1, 2, 3, 4, 6],
                            current: _browser.expCachedMusicConcurrency,
                            unit: '路并发',
                            onSelected: (v) => _updateBrowser(
                              _browser.copyWith(expCachedMusicConcurrency: v),
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ],
            ),
    );
  }
}
