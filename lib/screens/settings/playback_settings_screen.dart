import 'package:flutter/material.dart';

import '../../l10n/l10n_ext.dart';
import '../../models/playback_settings.dart';
import '../../services/audio_loudness_service.dart';
import '../../services/smb_stream_proxy.dart';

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
    final presets = [
      ('chi', context.l10n.langChinese),
      ('jpn', context.l10n.langJapanese),
      ('eng', context.l10n.langEnglish),
      ('kor', context.l10n.langKorean),
      ('fre', context.l10n.langFrench),
      ('ger', context.l10n.langGerman),
      ('rus', context.l10n.langRussian),
      ('spa', context.l10n.langSpanish),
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
                  Text(
                    context.l10n.langPrefCodeHint,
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
                context.l10n.seekPreviewQualityTitle,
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
                context.l10n.seekPreviewSpeedTitle,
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
                          unit: context.l10n.unitSecSuffix,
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
                        subtitle: Text(context.l10n.seekPreviewLimitSub(_settings.seekPreviewCacheMb)),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () => _pickIntOption(
                          title: context.l10n.seekPreviewLimitDialogTitle,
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
                          exampleHint: context.l10n.langExampleAudio,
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
                          exampleHint: context.l10n.langExampleSub,
                          onSaved: (v) => _update(
                            _settings.copyWith(preferredSubtitleLangs: v),
                          ),
                        ),
                      ),
                      const Divider(height: 1),
                      SwitchListTile(
                        secondary: const Icon(Icons.graphic_eq_rounded),
                        title: const Text('音频响度标准化（不改原文件）'),
                        subtitle: const Text('读取 App 内置响度缓存，保持原始文件哈希不变'),
                        value: _settings.loudnessEnabled,
                        onChanged: (v) =>
                            _update(_settings.copyWith(loudnessEnabled: v)),
                      ),
                      if (_settings.loudnessEnabled) ...[
                        const Divider(height: 1),
                        ListTile(
                          leading: const Icon(Icons.layers_outlined),
                          title: const Text('响度模式'),
                          subtitle: Text(
                            _settings.loudnessMode == AudioLoudnessMode.album
                                ? '专辑模式（保留曲目强弱对比）'
                                : '单曲模式（每首拉平到同一响度）',
                          ),
                          trailing: const Icon(Icons.chevron_right),
                          onTap: () async {
                            final picked = await showDialog<AudioLoudnessMode>(
                              context: context,
                              builder: (ctx) => SimpleDialog(
                                title: const Text('选择响度模式'),
                                children: [
                                  SimpleDialogOption(
                                    onPressed: () => Navigator.pop(ctx, AudioLoudnessMode.track),
                                    child: const Text('单曲模式（推荐随机播放）'),
                                  ),
                                  SimpleDialogOption(
                                    onPressed: () => Navigator.pop(ctx, AudioLoudnessMode.album),
                                    child: const Text('专辑模式（按目录聚合均值）'),
                                  ),
                                ],
                              ),
                            );
                            if (picked != null) {
                              await _update(_settings.copyWith(loudnessMode: picked));
                              AudioLoudnessService.instance.notifyDisplayChanged();
                            }
                          },
                        ),
                        const Divider(height: 1),
                        ListTile(
                          leading: const Icon(Icons.speed_rounded),
                          title: const Text('目标响度'),
                          subtitle: Text('${_settings.loudnessTargetLufs.toStringAsFixed(0)} LUFS'),
                          trailing: const Icon(Icons.chevron_right),
                          onTap: () async {
                            final picked = await showDialog<double>(
                              context: context,
                              builder: (ctx) => SimpleDialog(
                                title: const Text('选择目标响度'),
                                children: PlaybackSettings.loudnessTargetOptions
                                    .map(
                                      (v) => SimpleDialogOption(
                                        onPressed: () => Navigator.pop(ctx, v),
                                        child: Text(
                                          '${v.toStringAsFixed(0)} LUFS'
                                          '${v == -18.0 ? '（ReplayGain 2.0 基准）' : v == -16.0 ? '（推荐 / Apple Music）' : '（流媒体常用）'}',
                                        ),
                                      ),
                                    )
                                    .toList(),
                              ),
                            );
                            if (picked != null) {
                              _update(_settings.copyWith(loudnessTargetLufs: picked));
                            }
                          },
                        ),
                        const Divider(height: 1),
                        SwitchListTile(
                          secondary: const Icon(Icons.shield_outlined),
                          title: const Text('真峰值防削波保护'),
                          subtitle: const Text('限制最大拉高幅度，预留 1.0 dBTP 防爆音余量'),
                          value: _settings.loudnessPreventClipping,
                          onChanged: (v) =>
                              _update(_settings.copyWith(loudnessPreventClipping: v)),
                        ),
                        const Divider(height: 1),
                        SwitchListTile(
                          secondary: const Icon(Icons.equalizer_rounded),
                          title: const Text('未扫描曲目启用动态均衡兜底'),
                          subtitle: const Text('无缓存时使用轻量 dynaudnorm 实时均衡'),
                          value: _settings.loudnessFallbackDynaudnorm,
                          onChanged: (v) =>
                              _update(_settings.copyWith(loudnessFallbackDynaudnorm: v)),
                        ),
                        const Divider(height: 1),
                        SwitchListTile(
                          secondary: const Icon(Icons.auto_awesome_outlined),
                          title: const Text('播放未扫描曲目时后台补扫'),
                          subtitle: const Text('首次播放结束后供下次切歌直接命中'),
                          value: _settings.loudnessAutoScanOnPlay,
                          onChanged: (v) =>
                              _update(_settings.copyWith(loudnessAutoScanOnPlay: v)),
                        ),
                        const Divider(height: 1),
                        ListTile(
                          leading: const Icon(Icons.playlist_play_rounded),
                          title: const Text('手动扫描并发数'),
                          subtitle: Text('当前 ${_settings.loudnessScanConcurrency} 路并发（默认 4）'),
                          trailing: const Icon(Icons.chevron_right),
                          onTap: () => _pickIntOption(
                            title: '选择响度扫描并发数',
                            options: PlaybackSettings.loudnessConcurrencyOptions,
                            current: _settings.loudnessScanConcurrency,
                            unit: '路',
                            onSelected: (v) => _update(
                              _settings.copyWith(loudnessScanConcurrency: v),
                            ),
                          ),
                        ),
                        const Divider(height: 1),
                        ListTile(
                          leading: const Icon(Icons.delete_sweep_outlined),
                          title: const Text('清空响度扫描缓存'),
                          onTap: () async {
                            await AudioLoudnessService.instance.clearCache();
                            if (!mounted) return;
                            ScaffoldMessenger.of(context).showSnackBar(
                              const SnackBar(content: Text('已清空全部音频响度缓存')),
                            );
                          },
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

