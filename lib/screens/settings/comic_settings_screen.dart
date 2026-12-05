import 'package:flutter/material.dart';

import '../../l10n/l10n_ext.dart';
import '../../models/comic_settings.dart';

class ComicSettingsScreen extends StatefulWidget {
  const ComicSettingsScreen({super.key});

  @override
  State<ComicSettingsScreen> createState() => _ComicSettingsScreenState();
}

class _ComicSettingsScreenState extends State<ComicSettingsScreen> {
  ComicSettings _settings = const ComicSettings();
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final loaded = await ComicSettings.load();
    if (mounted) {
      setState(() {
        _settings = loaded;
        _loading = false;
      });
    }
  }

  Future<void> _update(ComicSettings next) async {
    setState(() => _settings = next);
    await next.save();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text(context.l10n.comicSettingsTitle)),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: const EdgeInsets.all(16),
              children: [
                Card(
                  child: Column(
                    children: [
                      SwitchListTile(
                        secondary: const Icon(Icons.bookmark_outline_rounded),
                        title: Text(context.l10n.rememberComicPosTitle),
                        subtitle: Text(context.l10n.rememberComicPosSub),
                        value: _settings.rememberComicPosition,
                        onChanged: (v) =>
                            _update(_settings.copyWith(rememberComicPosition: v)),
                      ),
                      const Divider(height: 1),
                      ListTile(
                        leading: const Icon(Icons.view_day_outlined),
                        title: Text(context.l10n.verticalEngineTitle),
                        subtitle: Text(_settings.verticalEngine.l10nLabel(context.l10n)),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () async {
                          final chosen =
                              await showModalBottomSheet<ComicVerticalEngine>(
                            context: context,
                            builder: (ctx) => SafeArea(
                              child: ListView(
                                shrinkWrap: true,
                                children: ComicVerticalEngine.values
                                    .map(
                                      (eng) => ListTile(
                                        title: Text(eng.l10nLabel(context.l10n)),
                                        subtitle: Text(
                                          eng.l10nDesc(context.l10n),
                                          style: const TextStyle(fontSize: 12),
                                        ),
                                        trailing: _settings.verticalEngine == eng
                                            ? const Icon(Icons.check)
                                            : null,
                                        onTap: () => Navigator.pop(ctx, eng),
                                      ),
                                    )
                                    .toList(),
                              ),
                            ),
                          );
                          if (chosen != null) {
                            await _update(
                                _settings.copyWith(verticalEngine: chosen));
                          }
                        },
                      ),
                      const Divider(height: 1),
                      ListTile(
                        leading: const Icon(Icons.high_quality_outlined),
                        title: Text(context.l10n.scaleAlgoTitle),
                        subtitle: Text(_settings.scaleAlgorithm.label),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () async {
                          final chosen =
                              await showModalBottomSheet<ComicScaleAlgorithm>(
                            context: context,
                            builder: (ctx) => SafeArea(
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: ComicScaleAlgorithm.values
                                    .map(
                                      (alg) => ListTile(
                                        title: Text(alg.label),
                                        trailing: _settings.scaleAlgorithm == alg
                                            ? const Icon(Icons.check)
                                            : null,
                                        onTap: () => Navigator.pop(ctx, alg),
                                      ),
                                    )
                                    .toList(),
                              ),
                            ),
                          );
                          if (chosen != null) {
                            await _update(
                                _settings.copyWith(scaleAlgorithm: chosen));
                          }
                        },
                      ),
                      const Divider(height: 1),
                      Padding(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 16, vertical: 10),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                                context.l10n.verticalDividerLabel(_settings.verticalDividerPx)),
                            Slider(
                              value: _settings.verticalDividerPx.toDouble(),
                              min: 1,
                              max: 10,
                              divisions: 9,
                              label: '${_settings.verticalDividerPx} px',
                              onChanged: (v) => _update(_settings.copyWith(
                                  verticalDividerPx: v.round())),
                            ),
                          ],
                        ),
                      ),
                      const Divider(height: 1),
                      Padding(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 16, vertical: 10),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                                context.l10n.slideshowIntervalLabel(_settings.slideshowSeconds)),
                            Slider(
                              value: _settings.slideshowSeconds.toDouble(),
                              min: 1,
                              max: 60,
                              divisions: 59,
                              label: context.l10n.unitSec(_settings.slideshowSeconds),
                              onChanged: (v) => _update(_settings.copyWith(
                                  slideshowSeconds: v.round())),
                            ),
                          ],
                        ),
                      ),
                      const Divider(height: 1),
                      Padding(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 16, vertical: 10),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(context.l10n.prefetchPagesLabel(_settings.prefetchPages)),
                            Slider(
                              value: _settings.prefetchPages.toDouble(),
                              min: 1,
                              max: 15,
                              divisions: 14,
                              label: context.l10n.unitPages(_settings.prefetchPages),
                              onChanged: (v) => _update(
                                  _settings.copyWith(prefetchPages: v.round())),
                            ),
                          ],
                        ),
                      ),
                      const Divider(height: 1),
                      ListTile(
                        leading: const Icon(Icons.memory_rounded),
                        title: Text(context.l10n.comicCacheSizeTitle),
                        subtitle: Text('${_settings.cacheSizeMb} MB'),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () async {
                          final chosen = await showModalBottomSheet<int>(
                            context: context,
                            builder: (ctx) => SafeArea(
                              child: ListView(
                                shrinkWrap: true,
                                children: ComicSettings.cacheSizeOptionsMb
                                    .map(
                                      (mb) => ListTile(
                                        title: Text('$mb MB'),
                                        trailing: _settings.cacheSizeMb == mb
                                            ? const Icon(Icons.check)
                                            : null,
                                        onTap: () => Navigator.pop(ctx, mb),
                                      ),
                                    )
                                    .toList(),
                              ),
                            ),
                          );
                          if (chosen != null) {
                            await _update(_settings.copyWith(cacheSizeMb: chosen));
                          }
                        },
                      ),
                      const Divider(height: 1),
                      SwitchListTile(
                        secondary: const Icon(Icons.auto_fix_high_outlined),
                        title: Text(context.l10n.sharpenFilterTitle),
                        subtitle: Text(context.l10n.sharpenFilterSub),
                        value: _settings.sharpenEnabled,
                        onChanged: (v) =>
                            _update(_settings.copyWith(sharpenEnabled: v)),
                      ),
                      if (_settings.sharpenEnabled) ...[
                        ListTile(
                          title: Text(context.l10n.sharpenFilterTypeTitle),
                          subtitle: Text(_settings.sharpenFilter.l10nLabel(context.l10n)),
                          trailing: const Icon(Icons.chevron_right),
                          onTap: () async {
                            final chosen =
                                await showModalBottomSheet<ComicSharpenFilter>(
                              context: context,
                              builder: (ctx) => SafeArea(
                                child: Column(
                                  mainAxisSize: MainAxisSize.min,
                                  children: ComicSharpenFilter.values
                                      .map(
                                        (f) => ListTile(
                                          title: Text(f.l10nLabel(context.l10n)),
                                          trailing: _settings.sharpenFilter == f
                                              ? const Icon(Icons.check)
                                              : null,
                                          onTap: () => Navigator.pop(ctx, f),
                                        ),
                                      )
                                      .toList(),
                                ),
                              ),
                            );
                            if (chosen != null) {
                              await _update(
                                  _settings.copyWith(sharpenFilter: chosen));
                            }
                          },
                        ),
                        Padding(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 16, vertical: 8),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                  context.l10n.sharpenStrengthLabel(_settings.sharpenStrength.toStringAsFixed(1))),
                              Slider(
                                value: _settings.sharpenStrength,
                                min: 0.1,
                                max: 2.0,
                                divisions: 19,
                                label:
                                    _settings.sharpenStrength.toStringAsFixed(1),
                                onChanged: (v) => _update(
                                    _settings.copyWith(sharpenStrength: v)),
                              ),
                            ],
                          ),
                        ),
                      ],
                      const Divider(height: 1),
                      SwitchListTile(
                        secondary: const Icon(Icons.photo_size_select_large_rounded),
                        title: Text(context.l10n.autoDownscaleTitle),
                        subtitle: Text(context.l10n.autoDownscaleSub),
                        value: _settings.autoDownscale,
                        onChanged: (v) =>
                            _update(_settings.copyWith(autoDownscale: v)),
                      ),
                      if (_settings.autoDownscale) ...[
                        ListTile(
                          title: Text(context.l10n.downscaleTargetRes),
                          subtitle: Text(context.l10n.downscaleTargetResSub(_settings.downscaleShortEdge)),
                          trailing: const Icon(Icons.chevron_right),
                          onTap: () async {
                            final chosen = await showModalBottomSheet<int>(
                              context: context,
                              builder: (ctx) => SafeArea(
                                child: ListView(
                                  shrinkWrap: true,
                                  children: ComicSettings.downscaleShortEdgeOptions
                                      .map(
                                        (px) => ListTile(
                                          title: Text('${px}p'),
                                          trailing: _settings.downscaleShortEdge == px
                                              ? const Icon(Icons.check)
                                              : null,
                                          onTap: () => Navigator.pop(ctx, px),
                                        ),
                                      )
                                      .toList(),
                                ),
                              ),
                            );
                            if (chosen != null) {
                              await _update(
                                  _settings.copyWith(downscaleShortEdge: chosen));
                            }
                          },
                        ),
                        ListTile(
                          title: Text(context.l10n.downscaleAlgoTitle),
                          subtitle: Text(_settings.downscaleAlgorithm.l10nLabel(context.l10n)),
                          trailing: const Icon(Icons.chevron_right),
                          onTap: () async {
                            final chosen = await showModalBottomSheet<ComicDownscaleAlgorithm>(
                              context: context,
                              builder: (ctx) => SafeArea(
                                child: ListView(
                                  shrinkWrap: true,
                                  children: ComicDownscaleAlgorithm.values
                                      .map(
                                        (alg) => ListTile(
                                          title: Text(alg.l10nLabel(context.l10n)),
                                          subtitle: Text(
                                            alg.l10nDesc(context.l10n),
                                            style: const TextStyle(fontSize: 12),
                                          ),
                                          trailing: _settings.downscaleAlgorithm == alg
                                              ? const Icon(Icons.check)
                                              : null,
                                          onTap: () => Navigator.pop(ctx, alg),
                                        ),
                                      )
                                      .toList(),
                                ),
                              ),
                            );
                            if (chosen != null) {
                              await _update(
                                  _settings.copyWith(downscaleAlgorithm: chosen));
                            }
                          },
                        ),
                        ListTile(
                          title: Text(context.l10n.downscaleFormatTitle),
                          subtitle: Text(_settings.downscaleFormat.l10nLabel(context.l10n)),
                          trailing: const Icon(Icons.chevron_right),
                          onTap: () async {
                            final chosen = await showModalBottomSheet<ComicDownscaleFormat>(
                              context: context,
                              builder: (ctx) => SafeArea(
                                child: ListView(
                                  shrinkWrap: true,
                                  children: ComicDownscaleFormat.values
                                      .map(
                                        (fmt) => ListTile(
                                          title: Text(fmt.l10nLabel(context.l10n)),
                                          subtitle: Text(
                                            fmt.l10nDesc(context.l10n),
                                            style: const TextStyle(fontSize: 12),
                                          ),
                                          trailing: _settings.downscaleFormat == fmt
                                              ? const Icon(Icons.check)
                                              : null,
                                          onTap: () => Navigator.pop(ctx, fmt),
                                        ),
                                      )
                                      .toList(),
                                ),
                              ),
                            );
                            if (chosen != null) {
                              await _update(
                                  _settings.copyWith(downscaleFormat: chosen));
                            }
                          },
                        ),
                        Padding(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 16, vertical: 8),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                _settings.downscaleFormat == ComicDownscaleFormat.png
                                    ? context.l10n.downscaleQualityPngHint(_settings.downscaleQuality)
                                    : context.l10n.downscaleQualityLabel(_settings.downscaleQuality),
                              ),
                              Slider(
                                value: _settings.downscaleQuality.toDouble(),
                                min: 30,
                                max: 100,
                                divisions: 14,
                                label: '${_settings.downscaleQuality}',
                                onChanged: (v) => _update(
                                    _settings.copyWith(downscaleQuality: v.round())),
                              ),
                            ],
                          ),
                        ),
                        Padding(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 16, vertical: 8),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(context.l10n.downscaleConcurrencyLabel(_settings.downscaleConcurrency)),
                              Slider(
                                value: _settings.downscaleConcurrency.toDouble(),
                                min: 1,
                                max: 6,
                                divisions: 5,
                                label: context.l10n.unitWorkers(_settings.downscaleConcurrency),
                                onChanged: (v) => _update(
                                    _settings.copyWith(downscaleConcurrency: v.round())),
                              ),
                            ],
                          ),
                        ),
                        SwitchListTile(
                          secondary: const Icon(Icons.science_rounded, color: Colors.amber),
                          title: Row(
                            children: [
                              Expanded(
                                child: Text(context.l10n.downscaleNativeEngineTitle),
                              ),
                              const SizedBox(width: 6),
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
                          subtitle: Text(context.l10n.downscaleNativeEngineSub),
                          value: _settings.downscaleNativeEngine,
                          onChanged: (v) => _update(
                              _settings.copyWith(downscaleNativeEngine: v)),
                        ),
                        SwitchListTile(
                          secondary: const Icon(Icons.science_rounded, color: Colors.amber),
                          title: Row(
                            children: [
                              Expanded(
                                child: Text(context.l10n.downscaleZeroReencodeTitle),
                              ),
                              const SizedBox(width: 6),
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
                          subtitle: Text(context.l10n.downscaleZeroReencodeSub),
                          value: _settings.downscaleZeroReencodeNative,
                          onChanged: (v) => _update(
                              _settings.copyWith(downscaleZeroReencodeNative: v)),
                        ),
                      ],
                      const Divider(height: 1),
                      SwitchListTile(
                        secondary: const Icon(Icons.bug_report_outlined),
                        title: Text(context.l10n.downscaleDebugTitle),
                        subtitle: Text(context.l10n.downscaleDebugSub),
                        value: _settings.downscaleDebug,
                        onChanged: (v) =>
                            _update(_settings.copyWith(downscaleDebug: v)),
                      ),
                    ],
                  ),
                ),
                Container(
                  margin: const EdgeInsets.only(top: 16, bottom: 8),
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                  decoration: BoxDecoration(
                    color: Colors.amber.withValues(alpha: 0.14),
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: Colors.amber.withValues(alpha: 0.45)),
                  ),
                  child: Row(
                    children: [
                      const Icon(Icons.science_rounded, size: 18, color: Colors.amber),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          context.l10n.experimentalSectionTitle,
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
                ),
                Card(
                  child: Column(
                    children: [
                      SwitchListTile(
                        secondary: const Icon(Icons.auto_fix_high_rounded, color: Colors.amber),
                        title: Text(context.l10n.expSharpenAccelTitle),
                        subtitle: Text(context.l10n.expSharpenAccelSub),
                        value: _settings.expSharpenAccel,
                        onChanged: (v) => _update(_settings.copyWith(expSharpenAccel: v)),
                      ),
                      if (_settings.expSharpenAccel)
                        ListTile(
                          title: Text(context.l10n.expSharpenModeTitle),
                          subtitle: Text(
                            _settings.expSharpenMode == ExpSharpenMode.nativeGpu
                                ? context.l10n.expSharpenModeGpu
                                : context.l10n.expSharpenModeCpu,
                          ),
                          trailing: const Icon(Icons.chevron_right),
                          onTap: () async {
                            final chosen = await showModalBottomSheet<ExpSharpenMode>(
                              context: context,
                              builder: (ctx) => SafeArea(
                                child: ListView(
                                  shrinkWrap: true,
                                  children: [
                                    ListTile(
                                      title: Text(context.l10n.expSharpenModeCpu),
                                      subtitle: Text(context.l10n.expSharpenModeCpuSub, style: const TextStyle(fontSize: 12)),
                                      trailing: _settings.expSharpenMode == ExpSharpenMode.nativeCpu ? const Icon(Icons.check) : null,
                                      onTap: () => Navigator.pop(ctx, ExpSharpenMode.nativeCpu),
                                    ),
                                    ListTile(
                                      title: Text(context.l10n.expSharpenModeGpu),
                                      subtitle: Text(context.l10n.expSharpenModeGpuSub, style: const TextStyle(fontSize: 12)),
                                      trailing: _settings.expSharpenMode == ExpSharpenMode.nativeGpu ? const Icon(Icons.check) : null,
                                      onTap: () => Navigator.pop(ctx, ExpSharpenMode.nativeGpu),
                                    ),
                                  ],
                                ),
                              ),
                            );
                            if (chosen != null) {
                              await _update(_settings.copyWith(expSharpenMode: chosen));
                            }
                          },
                        ),
                      const Divider(height: 1),
                      SwitchListTile(
                        secondary: const Icon(Icons.speed_rounded, color: Colors.amber),
                        title: Text(context.l10n.expHighOrderAccelTitle),
                        subtitle: Text(context.l10n.expHighOrderAccelSub),
                        value: _settings.expHighOrderAccel,
                        onChanged: (v) => _update(_settings.copyWith(expHighOrderAccel: v)),
                      ),
                      if (_settings.expHighOrderAccel)
                        ListTile(
                          title: Text(context.l10n.expHighOrderModeTitle),
                          subtitle: Text(
                            _settings.expHighOrderMode == ExpHighOrderMode.nativeMultiStage
                                ? context.l10n.expHighOrderModeNativeMulti
                                : context.l10n.expHighOrderModeDartOpt,
                          ),
                          trailing: const Icon(Icons.chevron_right),
                          onTap: () async {
                            final chosen = await showModalBottomSheet<ExpHighOrderMode>(
                              context: context,
                              builder: (ctx) => SafeArea(
                                child: ListView(
                                  shrinkWrap: true,
                                  children: [
                                    ListTile(
                                      title: Text(context.l10n.expHighOrderModeDartOpt),
                                      subtitle: Text(context.l10n.expHighOrderModeDartOptSub, style: const TextStyle(fontSize: 12)),
                                      trailing: _settings.expHighOrderMode == ExpHighOrderMode.dartOptimized ? const Icon(Icons.check) : null,
                                      onTap: () => Navigator.pop(ctx, ExpHighOrderMode.dartOptimized),
                                    ),
                                    ListTile(
                                      title: Text(context.l10n.expHighOrderModeNativeMulti),
                                      subtitle: Text(context.l10n.expHighOrderModeNativeMultiSub, style: const TextStyle(fontSize: 12)),
                                      trailing: _settings.expHighOrderMode == ExpHighOrderMode.nativeMultiStage ? const Icon(Icons.check) : null,
                                      onTap: () => Navigator.pop(ctx, ExpHighOrderMode.nativeMultiStage),
                                    ),
                                  ],
                                ),
                              ),
                            );
                            if (chosen != null) {
                              await _update(_settings.copyWith(expHighOrderMode: chosen));
                            }
                          },
                        ),
                      const Divider(height: 1),
                      SwitchListTile(
                        secondary: const Icon(Icons.folder_zip_outlined, color: Colors.amber),
                        title: Text(context.l10n.expZipInflateAccelTitle),
                        subtitle: Text(context.l10n.expZipInflateAccelSub),
                        value: _settings.expZipInflateAccel,
                        onChanged: (v) => _update(_settings.copyWith(expZipInflateAccel: v)),
                      ),
                      if (_settings.expZipInflateAccel)
                        ListTile(
                          title: Text(context.l10n.expZipInflateModeTitle),
                          subtitle: Text(
                            _settings.expZipInflateMode == ExpZipInflateMode.androidInflater
                                ? context.l10n.expZipInflateModeAndroid
                                : context.l10n.expZipInflateModeDartIo,
                          ),
                          trailing: const Icon(Icons.chevron_right),
                          onTap: () async {
                            final chosen = await showModalBottomSheet<ExpZipInflateMode>(
                              context: context,
                              builder: (ctx) => SafeArea(
                                child: ListView(
                                  shrinkWrap: true,
                                  children: [
                                    ListTile(
                                      title: Text(context.l10n.expZipInflateModeDartIo),
                                      subtitle: Text(context.l10n.expZipInflateModeDartIoSub, style: const TextStyle(fontSize: 12)),
                                      trailing: _settings.expZipInflateMode == ExpZipInflateMode.dartIoZlib ? const Icon(Icons.check) : null,
                                      onTap: () => Navigator.pop(ctx, ExpZipInflateMode.dartIoZlib),
                                    ),
                                    ListTile(
                                      title: Text(context.l10n.expZipInflateModeAndroid),
                                      subtitle: Text(context.l10n.expZipInflateModeAndroidSub, style: const TextStyle(fontSize: 12)),
                                      trailing: _settings.expZipInflateMode == ExpZipInflateMode.androidInflater ? const Icon(Icons.check) : null,
                                      onTap: () => Navigator.pop(ctx, ExpZipInflateMode.androidInflater),
                                    ),
                                  ],
                                ),
                              ),
                            );
                            if (chosen != null) {
                              await _update(_settings.copyWith(expZipInflateMode: chosen));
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


