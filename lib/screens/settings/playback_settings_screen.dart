import 'package:flutter/material.dart';

import '../../l10n/l10n_ext.dart';
import '../../models/playback_settings.dart';
import '../../services/thumbnail_service.dart';

class PlaybackSettingsScreen extends StatefulWidget {
  const PlaybackSettingsScreen({super.key});

  @override
  State<PlaybackSettingsScreen> createState() => _PlaybackSettingsScreenState();
}

class _PlaybackSettingsScreenState extends State<PlaybackSettingsScreen> {
  PlaybackSettings _settings = const PlaybackSettings();
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final loaded = await PlaybackSettings.load();
    if (mounted) {
      setState(() {
        _settings = loaded;
        _loading = false;
      });
    }
  }

  Future<void> _update(PlaybackSettings next) async {
    setState(() => _settings = next);
    await next.save();
  }

  Future<void> _pickIntOption({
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

  Future<void> _editLanguagePreference({
    required String title,
    required String current,
    required String exampleHint,
    required Future<void> Function(String) onSaved,
  }) async {
    final ctrl = TextEditingController(text: current);
    const presets = [
      ('chi', context.l10n.langChinese),
      ('jpn', context.l10n.langJapanese),
      ('eng', context.l10n.langEnglish),
      ('kor', context.l10n.langKorean),
      ('fre', context.l10n.langFrench),
      ('ger', '德语'),
      ('rus', '俄语'),
      ('spa', '西语'),
    ];
    final result = await showDialog<String>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) {
          final activeCodes = PlaybackSettings.parseLanguageCodes(ctrl.text);
          return AlertDialog(
            title: Text(title),
            content: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    '支持 MKVToolNix / ISO 639-2 标准语言代码（如 eng、chi、jpn），多个语言用逗号分隔，按优先级从左到右匹配：',
                    style: TextStyle(fontSize: 12.5, color: Colors.white70),
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: ctrl,
                    decoration: InputDecoration(
                      hintText: exampleHint,
                      border: const OutlineInputBorder(),
                      isDense: true,
                    ),
                    onChanged: (_) => setDialogState(() {}),
                  ),
                  const SizedBox(height: 12),
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: presets.map((p) {
                      final code = p.$1;
                      final label = p.$2;
                      final selected = activeCodes.contains(code);
                      return FilterChip(
                        label: Text('$code ($label)'),
                        selected: selected,
                        onSelected: (on) {
                          final list = PlaybackSettings.parseLanguageCodes(ctrl.text);
                          if (on) {
                            if (!list.contains(code)) list.add(code);
                          } else {
                            list.remove(code);
                          }
                          ctrl.text = list.join(',');
                          setDialogState(() {});
                        },
                      );
                    }).toList(),
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx, ''),
                child: Text(context.l10n.clear),
              ),
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: Text(context.l10n.cancel),
              ),
              FilledButton(
                onPressed: () {
                  final normalized =
                      PlaybackSettings.parseLanguageCodes(ctrl.text).join(',');
                  Navigator.pop(ctx, normalized);
                },
                child: Text(context.l10n.save),
              ),
            ],
          );
        },
      ),
    );
    ctrl.dispose();
    if (result != null) {
      await onSaved(result);
    }
  }

  String _seekPreviewTitle(SeekPreviewLevel level) {
    switch (level) {
      case SeekPreviewLevel.off:
        return '关闭';
      case SeekPreviewLevel.conservative:
        return '保守（1 路低速）';
      case SeekPreviewLevel.balanced:
        return '均衡（2 路并发，推荐）';
      case SeekPreviewLevel.aggressive:
        return '激进（3 路极速）';
    }
  }

  String _seekPreviewDesc(SeekPreviewLevel level) {
    switch (level) {
      case SeekPreviewLevel.off:
        return '不后台生成缩略图，拖动仅显示时间点';
      case SeekPreviewLevel.conservative:
        return '1 路串行抽帧并每帧间隔 120ms，缓冲时自动暂停，几乎不占带宽与 CPU';
      case SeekPreviewLevel.balanced:
        return '2 路并发抽帧、间隔 30ms，主播放器缓冲时让路，兼顾速度与流畅度';
      case SeekPreviewLevel.aggressive:
        return '3 路全速并发抽帧且无间隔休眠，适合本地或千兆局域网快速铺满全片预览';
    }
  }

  String _seekPreviewQualityTitle(SeekPreviewQuality q) {
    switch (q) {
      case SeekPreviewQuality.accurate:
        return '精确（1s/帧，上限 1000 帧）';
      case SeekPreviewQuality.balanced:
        return '均衡（4s/帧，上限 500 帧）';
      case SeekPreviewQuality.performance:
        return '性能（10s/帧，上限 300 帧）';
    }
  }

  String _seekPreviewQualityDesc(SeekPreviewQuality q) {
    switch (q) {
      case SeekPreviewQuality.accurate:
        return '高密度采样：1000 秒内每 1 秒 1 帧，超长视频均分 1000 帧，拖动预览最细腻';
      case SeekPreviewQuality.balanced:
        return '居中采样：每 4 秒 1 帧，上限 500 帧，兼顾预览精度、生成速度与磁盘占用';
      case SeekPreviewQuality.performance:
        return '省资源采样：每 10 秒 1 帧，上限 300 帧，生成极快且磁盘/内存占用极低';
    }
  }

  Future<void> _pickSeekPreviewQuality() async {
    final chosen = await showModalBottomSheet<SeekPreviewQuality>(
      context: context,
      builder: (ctx) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            Padding(
              padding: const EdgeInsets.all(16),
              child: Text(
                '进度条预览采样精度档位',
                style: Theme.of(context).textTheme.titleMedium,
              ),
            ),
            const Divider(height: 1),
            ...SeekPreviewQuality.values.map(
              (q) => ListTile(
                title: Text(q.l10nTitle(context.l10n)),
                subtitle: Text(
                  q.l10nDesc(context.l10n),
                  style: const TextStyle(fontSize: 12),
                ),
                isThreeLine: true,
                trailing: q == _settings.seekPreviewQuality
                    ? Icon(Icons.check,
                        color: Theme.of(context).colorScheme.primary)
                    : null,
                onTap: () => Navigator.pop(ctx, q),
              ),
            ),
          ],
        ),
      ),
    );
    if (chosen != null) {
      await _update(_settings.copyWith(seekPreviewQuality: chosen));
    }
  }

  Future<void> _pickSeekPreviewLevel() async {
    final chosen = await showModalBottomSheet<SeekPreviewLevel>(
      context: context,
      builder: (ctx) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            Padding(
              padding: const EdgeInsets.all(16),
              child: Text(
                '进度条拖动预览（240p 内存预生成）',
                style: Theme.of(context).textTheme.titleMedium,
              ),
            ),
            const Divider(height: 1),
            ...SeekPreviewLevel.values.map(
              (lv) => ListTile(
                title: Text(lv.l10nTitle(context.l10n)),
                subtitle: Text(
                  lv.l10nDesc(context.l10n),
                  style: const TextStyle(fontSize: 12),
                ),
                isThreeLine: true,
                trailing: lv == _settings.seekPreviewLevel
                    ? Icon(Icons.check,
                        color: Theme.of(context).colorScheme.primary)
                    : null,
                onTap: () => Navigator.pop(ctx, lv),
              ),
            ),
          ],
        ),
      ),
    );
    if (chosen != null) {
      await _update(_settings.copyWith(seekPreviewLevel: chosen));
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text(context.l10n.playbackSettingsTitle)),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: const EdgeInsets.all(16),
              children: [
                Text(context.l10n.networkSectionTitle, style: Theme.of(context).textTheme.titleSmall),
                const SizedBox(height: 8),
                Card(
                  child: Column(
                    children: [
                      ListTile(
                        leading: const Icon(Icons.timer_outlined),
                        title: Text(context.l10n.bufferSecondsTitle),
                        subtitle: Text(context.l10n.unitSec(_settings.cacheSeconds)),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () => _pickIntOption(
                          title: context.l10n.bufferSecondsTitle,
                          options: const [5, 10, 15, 30, 60],
                          current: _settings.cacheSeconds,
                          unit: '秒',
                          onSelected: (v) =>
                              _update(_settings.copyWith(cacheSeconds: v)),
                        ),
                      ),
                      const Divider(height: 1),
                      ListTile(
                        leading: const Icon(Icons.memory_rounded),
                        title: Text(context.l10n.bufferSizeMbTitle),
                        subtitle: Text('${_settings.bufferSizeMb} MB'),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () => _pickIntOption(
                          title: context.l10n.bufferSizeMbTitle,
                          options: PlaybackSettings.bufferSizeOptionsMb,
                          current: _settings.bufferSizeMb,
                          unit: 'MB',
                          onSelected: (v) =>
                              _update(_settings.copyWith(bufferSizeMb: v)),
                        ),
                      ),
                      const Divider(height: 1),
                      SwitchListTile(
                        secondary: const Icon(Icons.stop_circle_outlined),
                        title: Text(context.l10n.stopBufferOnExitTitle),
                        subtitle: Text(context.l10n.stopBufferOnExitSub),
                        value: _settings.stopBufferOnExit,
                        onChanged: (v) =>
                            _update(_settings.copyWith(stopBufferOnExit: v)),
                      ),
                      const Divider(height: 1),
                      SwitchListTile(
                        secondary: const Icon(Icons.headphones_rounded),
                        title: Text(context.l10n.backgroundPlaybackTitle),
                        subtitle: Text(context.l10n.backgroundPlaybackSub),
                        value: _settings.backgroundPlayback,
                        onChanged: (v) =>
                            _update(_settings.copyWith(backgroundPlayback: v)),
                      ),
                      const Divider(height: 1),
                      SwitchListTile(
                        secondary: const Icon(Icons.audiotrack_rounded),
                        title: Text(context.l10n.rememberAudioPosTitle),
                        subtitle: Text(context.l10n.rememberAudioPosSub),
                        value: _settings.rememberAudioPosition,
                        onChanged: (v) =>
                            _update(_settings.copyWith(rememberAudioPosition: v)),
                      ),
                      const Divider(height: 1),
                      ListTile(
                        leading: const Icon(Icons.preview_rounded),
                        title: Text(context.l10n.seekPreviewSpeedTitle),
                        subtitle: Text(_settings.seekPreviewLevel.l10nTitle(context.l10n)),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: _pickSeekPreviewLevel,
                      ),
                      const Divider(height: 1),
                      ListTile(
                        leading: const Icon(Icons.tune_rounded),
                        title: Text(context.l10n.seekPreviewQualityTitle),
                        subtitle: Text(_settings.seekPreviewQuality.l10nTitle(context.l10n)),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: _pickSeekPreviewQuality,
                      ),
                      const Divider(height: 1),
                      SwitchListTile(
                        secondary: const Icon(Icons.bug_report_outlined),
                        title: Text(context.l10n.seekPreviewDebugTitle),
                        subtitle: Text(context.l10n.seekPreviewDebugSub),
                        value: _settings.seekPreviewDebug,
                        onChanged: (v) =>
                            _update(_settings.copyWith(seekPreviewDebug: v)),
                      ),
                      const Divider(height: 1),
                      ListTile(
                        leading: const Icon(Icons.sd_storage_outlined),
                        title: Text(context.l10n.seekPreviewCacheLimitTitle),
                        subtitle: Text('${_settings.seekPreviewCacheMb} MB（默认 1024 MB，超限自动按最近使用清理）'),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () => _pickIntOption(
                          title: '拖动预览缓存空间上限（MB）',
                          options: PlaybackSettings.seekPreviewCacheOptionsMb,
                          current: _settings.seekPreviewCacheMb,
                          unit: 'MB',
                          onSelected: (v) => _update(
                            _settings.copyWith(seekPreviewCacheMb: v),
                          ),
                        ),
                      ),
                      const Divider(height: 1),
                      ListTile(
                        leading: const Icon(Icons.photo_library_outlined),
                        title: Text(context.l10n.thumbConcurrencyTitle),
                        subtitle: Text(context.l10n.thumbConcurrencySub(_settings.thumbnailConcurrency)),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () => _pickIntOption(
                          title: context.l10n.thumbConcurrencyTitle,
                          options: const [1, 2, 3],
                          current: _settings.thumbnailConcurrency,
                          unit: '路',
                          onSelected: (v) async {
                            ThumbnailService.instance.setMaxWorkers(v);
                            await _update(
                              _settings.copyWith(thumbnailConcurrency: v),
                            );
                          },
                        ),
                      ),
                      const Divider(height: 1),
                      ListTile(
                        leading: const Icon(Icons.audiotrack_outlined),
                        title: Text(context.l10n.prefAudioLangTitle),
                        subtitle: Text(
                          _settings.preferredAudioLangs.isEmpty
                              ? context.l10n.unspecifiedDefault
                              : _settings.preferredAudioLangs,
                        ),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () => _editLanguagePreference(
                          title: context.l10n.prefAudioLangTitle,
                          current: _settings.preferredAudioLangs,
                          exampleHint: '例如: jpn,chi,eng',
                          onSaved: (v) => _update(
                            _settings.copyWith(preferredAudioLangs: v),
                          ),
                        ),
                      ),
                      const Divider(height: 1),
                      ListTile(
                        leading: const Icon(Icons.subtitles_outlined),
                        title: Text(context.l10n.prefSubLangTitle),
                        subtitle: Text(
                          _settings.preferredSubtitleLangs.isEmpty
                              ? context.l10n.unspecifiedDefault
                              : _settings.preferredSubtitleLangs,
                        ),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () => _editLanguagePreference(
                          title: context.l10n.prefSubLangTitle,
                          current: _settings.preferredSubtitleLangs,
                          exampleHint: '例如: chi,zho,eng',
                          onSaved: (v) => _update(
                            _settings.copyWith(preferredSubtitleLangs: v),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
    );
  }
}

