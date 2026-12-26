import 'dart:convert';

import 'package:flutter/material.dart';

import '../../l10n/l10n_ext.dart';
import '../../models/browser_settings.dart';
import '../../models/comic_settings.dart';
import '../../models/playback_settings.dart';
import '../../models/smb_settings.dart';
import '../../services/app_database.dart';
import '../../services/comic_downscale_service.dart';
import '../../services/smb2_avio_service.dart';
import '../../services/smb_stream_proxy.dart';
import '../../services/thumbnail_service.dart';

/// 集中管理的【实验性功能】设置页：
/// 按类型分为「视频缩略图与拖动预览」「网络与代理传输」「漫画阅读与解压」三个分区，
/// 并内置前置依赖自动联动开关：
/// - 开启 B 时若前置依赖 A 未开启，会自动开启 A 并告知用户，记录为“联动开启”；
/// - 关闭 B 时若 A 仅由联动开启（且无其他依赖者），会联动关闭 A；
/// - 若 A 是用户手动开启的，关闭 B 时不会联动关闭 A。
class ExperimentalSettingsScreen extends StatefulWidget {
  const ExperimentalSettingsScreen({super.key});

  @override
  State<ExperimentalSettingsScreen> createState() =>
      _ExperimentalSettingsScreenState();
}

class _ExperimentalSettingsScreenState
    extends State<ExperimentalSettingsScreen> {
  static const _autoDepsKey = 'exp_auto_enabled_deps_v1';

  // 子功能 -> 所需前置依赖列表
  static const Map<String, List<String>> _dependencies = {
    'expThumbLocalHighConc': ['thumbNativeEngine'],
  };

  // 记录 parentKey -> 自动开启它的 childKeys（不在 map 中代表由用户手动开启）
  final Map<String, Set<String>> _autoEnabledBy = {};

  SmbSettings _smb = const SmbSettings();
  BrowserSettings _browser = const BrowserSettings();
  PlaybackSettings _pb = const PlaybackSettings();
  ComicSettings _comic = const ComicSettings();
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _loadAll();
  }

  Future<void> _loadAll() async {
    final results = await Future.wait([
      SmbSettings.load(),
      BrowserSettings.load(forceRefresh: true),
      PlaybackSettings.load(forceRefresh: true),
      ComicSettings.load(),
      AppDatabase.instance.getKv(_autoDepsKey),
    ]);
    final rawDeps = results[4] as String?;
    _autoEnabledBy.clear();
    if (rawDeps != null && rawDeps.isNotEmpty) {
      try {
        final decoded = jsonDecode(rawDeps) as Map<String, dynamic>;
        decoded.forEach((k, v) {
          if (v is List) {
            final set = v.whereType<String>().toSet();
            if (set.isNotEmpty) _autoEnabledBy[k] = set;
          }
        });
      } catch (_) {}
    }
    if (!mounted) return;
    setState(() {
      _smb = results[0] as SmbSettings;
      _browser = results[1] as BrowserSettings;
      _pb = results[2] as PlaybackSettings;
      _comic = results[3] as ComicSettings;
      _loading = false;
    });
  }

  Future<void> _saveAutoDeps() async {
    final map = <String, List<String>>{};
    _autoEnabledBy.forEach((k, v) {
      if (v.isNotEmpty) map[k] = v.toList();
    });
    await AppDatabase.instance.setKv(_autoDepsKey, jsonEncode(map));
  }

  bool _getFeatureValue(String key) {
    switch (key) {
      case 'thumbNativeEngine':
        return _pb.thumbNativeEngine;
      case 'expThumbLocalHighConc':
        return _browser.expThumbLocalHighConc;
      default:
        return false;
    }
  }

  String _getFeatureLabel(String key) {
    switch (key) {
      case 'thumbNativeEngine':
        return context.l10n.thumbNativeTitle;
      case 'expThumbLocalHighConc':
        return context.l10n.expThumbLocalHighConcTitle;
      default:
        return key;
    }
  }

  Future<void> _applyFeatureValue(String key, bool value) async {
    switch (key) {
      case 'thumbNativeEngine':
        final next = _pb.copyWith(thumbNativeEngine: value);
        _pb = next;
        ThumbnailService.instance.setNativeEngine(value);
        await next.save();
        break;
      case 'expThumbLocalHighConc':
        final next = _browser.copyWith(expThumbLocalHighConc: value);
        _browser = next;
        ThumbnailService.instance.syncExpOptions(next);
        await next.save();
        break;
    }
  }

  Future<void> _toggleWithDependencies(String key, bool enable) async {
    final messages = <String>[];

    if (enable) {
      // 用户手动开启某个功能时，若它之前被标记为“联动开启”，转为“手动开启”
      if (_autoEnabledBy.remove(key) != null) {
        await _saveAutoDeps();
      }
      final reqs = _dependencies[key] ?? const [];
      for (final parent in reqs) {
        if (!_getFeatureValue(parent)) {
          await _applyFeatureValue(parent, true);
          _autoEnabledBy.putIfAbsent(parent, () => <String>{}).add(key);
          messages.add('已自动开启前置依赖「${_getFeatureLabel(parent)}」');
        }
      }
      await _applyFeatureValue(key, true);
    } else {
      await _applyFeatureValue(key, false);
      _autoEnabledBy.remove(key);
      final reqs = _dependencies[key] ?? const [];
      for (final parent in reqs) {
        final holders = _autoEnabledBy[parent];
        if (holders != null) {
          holders.remove(key);
          if (holders.isEmpty) {
            _autoEnabledBy.remove(parent);
            if (_getFeatureValue(parent)) {
              await _applyFeatureValue(parent, false);
              messages.add('已联动关闭「${_getFeatureLabel(parent)}」');
            }
          }
        }
      }
    }

    await _saveAutoDeps();
    if (!mounted) return;
    setState(() {});
    if (messages.isNotEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(messages.join('\n'))),
      );
    }
  }

  Future<void> _updateSmb(SmbSettings next) async {
    setState(() => _smb = next);
    await next.save();
    await SmbStreamProxy.instance.reloadSettings();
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

  Widget _sectionHeader(IconData icon, String title) {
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

  Widget _badgeTitle(String title) {
    return Row(
      children: [
        Expanded(child: Text(title)),
        if (_autoEnabledBy.isNotEmpty) const SizedBox(width: 4),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final nativeAutoOn = _autoEnabledBy.containsKey('thumbNativeEngine');
    return Scaffold(
      appBar: AppBar(title: Text(l.experimentalMenuTitle)),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
              children: [
                // 分区 1：视频缩略图与拖动预览
                _sectionHeader(Icons.movie_filter_rounded, l.expCatVideoPreview),
                Card(
                  child: Column(
                    children: [
                      SwitchListTile(
                        secondary: const Icon(Icons.science_rounded,
                            color: Colors.amber),
                        title: _badgeTitle(l.expLibsmb2AvioTitle),
                        subtitle: Text(l.expLibsmb2AvioSub),
                        value: _smb.expLibsmb2AvioEnabled,
                        onChanged: (v) => _updateSmb(
                          _smb.copyWith(expLibsmb2AvioEnabled: v),
                        ),
                      ),
                      const Divider(height: 1),
                      SwitchListTile(
                        secondary: const Icon(Icons.folder_shared_rounded,
                            color: Colors.amber),
                        title: Text(l.expLibsmb2FsTitle),
                        subtitle: Text(l.expLibsmb2FsSub),
                        value: _smb.expLibsmb2FsEnabled,
                        onChanged: (v) => _updateSmb(
                          _smb.copyWith(expLibsmb2FsEnabled: v),
                        ),
                      ),
                      const Divider(height: 1),
                      SwitchListTile(
                        secondary: const Icon(Icons.speed_rounded,
                            color: Colors.amber),
                        title: Text(l.expLibsmb2StreamTitle),
                        subtitle: Text(l.expLibsmb2StreamSub),
                        value: _smb.expLibsmb2StreamEnabled,
                        onChanged: (v) => _updateSmb(
                          _smb.copyWith(expLibsmb2StreamEnabled: v),
                        ),
                      ),
                      if (_smb.expLibsmb2AvioEnabled) ...[
                        const Divider(height: 1),
                        ListTile(
                          leading: const Icon(Icons.view_stream_rounded,
                              color: Colors.amber),
                          title: Text(l.expLibsmb2AvioBlockTitle),
                          subtitle: Text('${_smb.expLibsmb2AvioBlockKb} KB'),
                          trailing: const Icon(Icons.chevron_right),
                          onTap: () => _pickInt(
                            title: l.expLibsmb2AvioBlockTitle,
                            options: const [256, 512, 1024],
                            current: _smb.expLibsmb2AvioBlockKb,
                            unit: 'KB',
                            onSelected: (v) => _updateSmb(
                                _smb.copyWith(expLibsmb2AvioBlockKb: v)),
                          ),
                        ),
                        const Divider(height: 1),
                        ListTile(
                          leading: const Icon(Icons.memory_rounded,
                              color: Colors.amber),
                          title: Text(l.expLibsmb2AvioBufferTitle),
                          subtitle: Text('${_smb.expLibsmb2AvioBufferKb} KB'),
                          trailing: const Icon(Icons.chevron_right),
                          onTap: () => _pickInt(
                            title: l.expLibsmb2AvioBufferTitle,
                            options: const [64, 128, 256],
                            current: _smb.expLibsmb2AvioBufferKb,
                            unit: 'KB',
                            onSelected: (v) => _updateSmb(
                                _smb.copyWith(expLibsmb2AvioBufferKb: v)),
                          ),
                        ),
                        const Divider(height: 1),
                        ListTile(
                          leading: const Icon(Icons.timelapse_rounded,
                              color: Colors.amber),
                          title: Text(l.expLibsmb2AvioBucketTitle),
                          subtitle: Text('${_smb.expLibsmb2AvioBucketMs} ms'),
                          trailing: const Icon(Icons.chevron_right),
                          onTap: () => _pickInt(
                            title: l.expLibsmb2AvioBucketTitle,
                            options: const [500, 1000, 2000],
                            current: _smb.expLibsmb2AvioBucketMs,
                            unit: 'ms',
                            onSelected: (v) => _updateSmb(
                                _smb.copyWith(expLibsmb2AvioBucketMs: v)),
                          ),
                        ),
                        const Divider(height: 1),
                        ListTile(
                          leading: const Icon(Icons.cleaning_services_outlined,
                              color: Colors.amber),
                          title: Text(l.expLibsmb2AvioClearCacheTitle),
                          subtitle: Text(l.expLibsmb2AvioClearCacheSub),
                          onTap: () async {
                            await Smb2AvioService.instance.clearDiskCache();
                            if (mounted) {
                              ScaffoldMessenger.of(context).showSnackBar(
                                SnackBar(
                                    content: Text(l.expLibsmb2AvioCacheCleared)),
                              );
                            }
                          },
                        ),
                      ],
                      const Divider(height: 1),
                      SwitchListTile(
                        secondary: const Icon(Icons.hardware_rounded,
                            color: Colors.amber),
                        title: Row(
                          children: [
                            Expanded(child: Text(l.thumbNativeTitle)),
                            if (nativeAutoOn)
                              Container(
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 6, vertical: 2),
                                decoration: BoxDecoration(
                                  color: Colors.amber.withValues(alpha: 0.2),
                                  borderRadius: BorderRadius.circular(4),
                                  border: Border.all(
                                      color:
                                          Colors.amber.withValues(alpha: 0.5)),
                                ),
                                child: Text(
                                  l.expAutoLinkedBadge,
                                  style: const TextStyle(
                                    color: Colors.amber,
                                    fontSize: 10,
                                    fontWeight: FontWeight.w700,
                                  ),
                                ),
                              ),
                          ],
                        ),
                        subtitle: Text(l.thumbNativeSub),
                        value: _pb.thumbNativeEngine,
                        onChanged: (v) =>
                            _toggleWithDependencies('thumbNativeEngine', v),
                      ),
                      const Divider(height: 1),
                      SwitchListTile(
                        secondary: const Icon(Icons.speed_rounded,
                            color: Colors.amber),
                        title: Text(l.expThumbLocalHighConcTitle),
                        subtitle: Text(
                            '${l.expThumbLocalHighConcSub}\n${l.expRequiresLabel(l.thumbNativeTitle)}'),
                        isThreeLine: true,
                        value: _browser.expThumbLocalHighConc,
                        onChanged: (v) => _toggleWithDependencies(
                            'expThumbLocalHighConc', v),
                      ),
                      const Divider(height: 1),
                      SwitchListTile(
                        secondary: const Icon(Icons.flash_on_rounded,
                            color: Colors.amber),
                        title: Text(l.expThumbFastHeadTitle),
                        subtitle: Text(l.expThumbFastHeadSub),
                        value: _browser.expThumbFastHead,
                        onChanged: (v) => _updateBrowser(
                            _browser.copyWith(expThumbFastHead: v)),
                      ),
                      const Divider(height: 1),
                      SwitchListTile(
                        secondary:
                            const Icon(Icons.tune_rounded, color: Colors.amber),
                        title: Text(l.expThumbSlimFfmpegTitle),
                        subtitle: Text(l.expThumbSlimFfmpegSub),
                        value: _browser.expThumbSlimFfmpeg,
                        onChanged: (v) => _updateBrowser(
                            _browser.copyWith(expThumbSlimFfmpeg: v)),
                      ),
                      const Divider(height: 1),
                      SwitchListTile(
                        secondary: const Icon(Icons.pan_tool_alt_rounded,
                            color: Colors.amber),
                        title: Text(l.expThumbScrollDebounceTitle),
                        subtitle: Text(l.expThumbScrollDebounceSub),
                        value: _browser.expThumbScrollDebounceCancel,
                        onChanged: (v) => _updateBrowser(_browser.copyWith(
                            expThumbScrollDebounceCancel: v)),
                      ),
                    ],
                  ),
                ),

                // 分区 2：网络与代理传输
                _sectionHeader(Icons.lan_rounded, l.expCatNetworkProxy),
                Card(
                  child: Column(
                    children: [
                      SwitchListTile(
                        secondary:
                            const Icon(Icons.bolt_rounded, color: Colors.amber),
                        title: Text(l.expProxyOptTitle),
                        subtitle: Text(l.expProxyOptSub),
                        value: _smb.expProxyOptEnabled,
                        onChanged: (v) =>
                            _updateSmb(_smb.copyWith(expProxyOptEnabled: v)),
                      ),
                      if (_smb.expProxyOptEnabled) ...[
                        const Divider(height: 1),
                        ListTile(
                          title: Text(l.expProxyModeTitle),
                          subtitle: Text(
                            _smb.expProxyMode == ExpProxyMode.nativeProxy
                                ? l.expProxyModeThroughput
                                : l.expProxyModeLowLatency,
                          ),
                          trailing: const Icon(Icons.chevron_right),
                          onTap: () async {
                            final chosen =
                                await showModalBottomSheet<ExpProxyMode>(
                              context: context,
                              builder: (ctx) => SafeArea(
                                child: ListView(
                                  shrinkWrap: true,
                                  children: [
                                    ListTile(
                                      title: Text(l.expProxyModeLowLatency),
                                      subtitle: Text(
                                          l.expProxyModeLowLatencySub,
                                          style: const TextStyle(fontSize: 12)),
                                      trailing: _smb.expProxyMode ==
                                              ExpProxyMode.isolateProxy
                                          ? const Icon(Icons.check)
                                          : null,
                                      onTap: () => Navigator.pop(
                                          ctx, ExpProxyMode.isolateProxy),
                                    ),
                                    ListTile(
                                      title: Text(l.expProxyModeThroughput),
                                      subtitle: Text(
                                          l.expProxyModeThroughputSub,
                                          style: const TextStyle(fontSize: 12)),
                                      trailing: _smb.expProxyMode ==
                                              ExpProxyMode.nativeProxy
                                          ? const Icon(Icons.check)
                                          : null,
                                      onTap: () => Navigator.pop(
                                          ctx, ExpProxyMode.nativeProxy),
                                    ),
                                  ],
                                ),
                              ),
                            );
                            if (chosen != null) {
                              await _updateSmb(
                                  _smb.copyWith(expProxyMode: chosen));
                            }
                          },
                        ),
                      ],
                    ],
                  ),
                ),

                // 分区 3：漫画阅读与解压
                _sectionHeader(Icons.menu_book_rounded, l.expCatComicReader),
                Card(
                  child: Column(
                    children: [
                      SwitchListTile(
                        secondary: const Icon(Icons.transform_rounded,
                            color: Colors.amber),
                        title: Text(l.downscaleNativeEngineTitle),
                        subtitle: Text(l.downscaleNativeEngineSub),
                        value: _comic.downscaleNativeEngine,
                        onChanged: (v) => _updateComic(
                            _comic.copyWith(downscaleNativeEngine: v)),
                      ),
                      const Divider(height: 1),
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
                        secondary: const Icon(Icons.compress_rounded,
                            color: Colors.amber),
                        title: Text(l.expComicThumbCompressTitle),
                        subtitle: Text(l.expComicThumbCompressSub),
                        value: _browser.expComicThumbCompress,
                        onChanged: (v) async {
                          ThumbnailService.instance.setComicThumbCompress(v);
                          await _updateBrowser(
                              _browser.copyWith(expComicThumbCompress: v));
                        },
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
              ],
            ),
    );
  }
}
