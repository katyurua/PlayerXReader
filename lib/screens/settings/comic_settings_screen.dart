import 'package:flutter/material.dart';

import '../../models/comic_settings.dart';
import '../../services/streaming_zip_reader.dart';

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
      appBar: AppBar(title: const Text('漫画设置')),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: const EdgeInsets.all(16),
              children: [
                Card(
                  child: Column(
                    children: [
                      ListTile(
                        leading: const Icon(Icons.high_quality_outlined),
                        title: const Text('图片缩放算法'),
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
                                '条漫黑线宽度：${_settings.verticalDividerPx} px'),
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
                                '幻灯片自动翻页间隔：${_settings.slideshowSeconds} 秒'),
                            Slider(
                              value: _settings.slideshowSeconds.toDouble(),
                              min: 1,
                              max: 60,
                              divisions: 59,
                              label: '${_settings.slideshowSeconds} 秒',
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
                            Text('预读缓存页数（下一张图片）：${_settings.prefetchPages} 页'),
                            Slider(
                              value: _settings.prefetchPages.toDouble(),
                              min: 1,
                              max: 15,
                              divisions: 14,
                              label: '${_settings.prefetchPages} 页',
                              onChanged: (v) => _update(
                                  _settings.copyWith(prefetchPages: v.round())),
                            ),
                          ],
                        ),
                      ),
                      const Divider(height: 1),
                      ListTile(
                        leading: const Icon(Icons.memory_rounded),
                        title: const Text('漫画独立缓存大小'),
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
                        title: const Text('锐化滤镜'),
                        subtitle: const Text('手动开启图片锐化增强'),
                        value: _settings.sharpenEnabled,
                        onChanged: (v) =>
                            _update(_settings.copyWith(sharpenEnabled: v)),
                      ),
                      if (_settings.sharpenEnabled) ...[
                        ListTile(
                          title: const Text('锐化滤镜类型'),
                          subtitle: Text(_settings.sharpenFilter.label),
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
                                          title: Text(f.label),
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
                                  '锐化程度：${_settings.sharpenStrength.toStringAsFixed(1)}'),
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
                    ],
                  ),
                ),
              ],
            ),
    );
  }
}


