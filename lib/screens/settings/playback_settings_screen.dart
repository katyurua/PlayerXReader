import 'package:flutter/material.dart';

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
      ('chi', '中文'),
      ('jpn', '日语'),
      ('eng', '英语'),
      ('kor', '韩语'),
      ('fre', '法语'),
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
                child: const Text('清空'),
              ),
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: () {
                  final normalized =
                      PlaybackSettings.parseLanguageCodes(ctrl.text).join(',');
                  Navigator.pop(ctx, normalized);
                },
                child: const Text('保存'),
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

  String _seekPreviewLabel(SeekPreviewMode mode) {
    switch (mode) {
      case SeekPreviewMode.off:
        return '关闭';
      case SeekPreviewMode.liveKeyframe:
        return '模式 1：实时画面预览（拖动暂停，仅定位关键帧）';
      case SeekPreviewMode.floatingThumb:
        return '模式 2：悬浮缩略图预览（不暂停播放）';
    }
  }

  Future<void> _pickSeekPreviewMode() async {
    final chosen = await showModalBottomSheet<SeekPreviewMode>(
      context: context,
      builder: (ctx) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            Padding(
              padding: const EdgeInsets.all(16),
              child: Text(
                '进度条拖动预览',
                style: Theme.of(context).textTheme.titleMedium,
              ),
            ),
            const Divider(height: 1),
            ...SeekPreviewMode.values.map(
              (m) => ListTile(
                title: Text(_seekPreviewLabel(m)),
                trailing: m == _settings.seekPreviewMode
                    ? Icon(Icons.check,
                        color: Theme.of(context).colorScheme.primary)
                    : null,
                onTap: () => Navigator.pop(ctx, m),
              ),
            ),
          ],
        ),
      ),
    );
    if (chosen != null) {
      await _update(_settings.copyWith(seekPreviewMode: chosen));
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('播放设置')),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: const EdgeInsets.all(16),
              children: [
                Text('网络设置', style: Theme.of(context).textTheme.titleSmall),
                const SizedBox(height: 8),
                Card(
                  child: Column(
                    children: [
                      ListTile(
                        leading: const Icon(Icons.timer_outlined),
                        title: const Text('缓冲大小（秒）'),
                        subtitle: Text('${_settings.cacheSeconds} 秒'),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () => _pickIntOption(
                          title: '缓冲大小（秒）',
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
                        title: const Text('缓存大小（MB）'),
                        subtitle: Text('${_settings.bufferSizeMb} MB'),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () => _pickIntOption(
                          title: '缓存大小（MB）',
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
                        title: const Text('退出播放视频时立即停止缓冲'),
                        subtitle: const Text('返回目录时立刻释放网络与解码缓冲'),
                        value: _settings.stopBufferOnExit,
                        onChanged: (v) =>
                            _update(_settings.copyWith(stopBufferOnExit: v)),
                      ),
                      const Divider(height: 1),
                      SwitchListTile(
                        secondary: const Icon(Icons.headphones_rounded),
                        title: const Text('后台播放'),
                        subtitle: const Text('锁屏或切出应用后继续播放，并在通知栏显示媒体控制'),
                        value: _settings.backgroundPlayback,
                        onChanged: (v) =>
                            _update(_settings.copyWith(backgroundPlayback: v)),
                      ),
                      const Divider(height: 1),
                      SwitchListTile(
                        secondary: const Icon(Icons.audiotrack_rounded),
                        title: const Text('记忆音频播放位置'),
                        subtitle: const Text('关闭时每次播放音频都从头开始；开启则断点续播'),
                        value: _settings.rememberAudioPosition,
                        onChanged: (v) =>
                            _update(_settings.copyWith(rememberAudioPosition: v)),
                      ),
                      const Divider(height: 1),
                      ListTile(
                        leading: const Icon(Icons.preview_rounded),
                        title: const Text('进度条拖动预览'),
                        subtitle: Text(_seekPreviewLabel(_settings.seekPreviewMode)),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: _pickSeekPreviewMode,
                      ),
                      const Divider(height: 1),
                      ListTile(
                        leading: const Icon(Icons.photo_library_outlined),
                        title: const Text('缩略图提取并发数'),
                        subtitle: Text('${_settings.thumbnailConcurrency} 路（默认 1 路，低带宽占用）'),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () => _pickIntOption(
                          title: '缩略图提取并发数',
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
                        title: const Text('偏好音频语言'),
                        subtitle: Text(
                          _settings.preferredAudioLangs.isEmpty
                              ? '未指定（使用默认音轨）'
                              : _settings.preferredAudioLangs,
                        ),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () => _editLanguagePreference(
                          title: '偏好音频语言',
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
                        title: const Text('偏好字幕语言'),
                        subtitle: Text(
                          _settings.preferredSubtitleLangs.isEmpty
                              ? '未指定（使用默认字幕）'
                              : _settings.preferredSubtitleLangs,
                        ),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () => _editLanguagePreference(
                          title: '偏好字幕语言',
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

