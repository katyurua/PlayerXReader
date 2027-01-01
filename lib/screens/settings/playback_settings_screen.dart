import 'package:flutter/material.dart';

import '../../l10n/l10n_ext.dart';
import '../../models/playback_settings.dart';
import '../../services/smb_stream_proxy.dart';
import 'subtitle_settings_screen.dart';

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

  Future<void> _pickNightAudioMode() async {
    final chosen = await showModalBottomSheet<NightAudioMode>(
      context: context,
      builder: (ctx) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            Padding(
              padding: const EdgeInsets.all(16),
              child: Text(
                '夜间音频模式（动态压缩）',
                style: Theme.of(context).textTheme.titleMedium,
              ),
            ),
            const Divider(height: 1),
            ...NightAudioMode.values.map(
              (mode) => ListTile(
                title: Text(PlaybackSettings.labelForNightAudioMode(mode)),
                subtitle: Text(PlaybackSettings.descForNightAudioMode(mode)),
                trailing: mode == _settings.nightAudioMode
                    ? const Icon(Icons.check)
                    : null,
                onTap: () => Navigator.pop(ctx, mode),
              ),
            ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
    if (chosen != null) {
      await _update(_settings.copyWith(nightAudioMode: chosen));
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
                        title: const Text('视频后台播放'),
                        subtitle: const Text('退至桌面或锁屏时继续播放视频音频（与音频设置独立）'),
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
                      ListTile(
                        leading: const Icon(Icons.closed_caption_outlined),
                        title: const Text('字幕设置'),
                        subtitle: Text(
                          '${_settings.subtitleScaleMode == SubtitleScaleMode.video ? "按视频" : _settings.subtitleScaleMode == SubtitleScaleMode.fixed ? "固定" : "按窗口"}'
                          ' · 字号 ${_settings.subtitleFontSize.round()}'
                          ' · 横 ${_settings.subtitleScaleLandscape.toStringAsFixed(2)}x'
                          ' / 竖 ${_settings.subtitleScalePortrait.toStringAsFixed(2)}x',
                        ),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () async {
                          await Navigator.of(context).push(
                            MaterialPageRoute<void>(
                              builder: (_) => const SubtitleSettingsScreen(),
                            ),
                          );
                          if (mounted) await _load();
                        },
                      ),
                      const Divider(height: 1),
                      ListTile(
                        leading: const Icon(Icons.nightlight_outlined),
                        title: const Text('夜间音频模式'),
                        subtitle: Text(
                          PlaybackSettings.labelForNightAudioMode(
                            _settings.nightAudioMode,
                          ),
                        ),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: _pickNightAudioMode,
                      ),
                      const Divider(height: 1),
                      SwitchListTile(
                        secondary: const Icon(Icons.speed_outlined),
                        title: const Text('极速渲染模式'),
                        subtitle: const Text(
                          '使用 bilinear 缩放并关闭抖动，降低 4K60 或中低端 GPU 负载；重开视频生效',
                        ),
                        value: _settings.fastRenderMode,
                        onChanged: (v) =>
                            _update(_settings.copyWith(fastRenderMode: v)),
                      ),
                    ],
                  ),
                ),
              ],
            ),
    );
  }
}

