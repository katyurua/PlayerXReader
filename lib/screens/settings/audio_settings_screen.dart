import 'package:flutter/material.dart';

import '../../models/playback_settings.dart';
import '../../services/audio_loudness_service.dart';
import '../../services/media3_audio_service.dart';
import '../../services/mini_audio_player_service.dart';

/// 独立音频设置页：与视频播放设置完全分离。
/// 包含：音频后台播放、记忆进度、响度标准化、默认歌词排版。
class AudioSettingsScreen extends StatefulWidget {
  const AudioSettingsScreen({super.key});

  @override
  State<AudioSettingsScreen> createState() => _AudioSettingsScreenState();
}

class _AudioSettingsScreenState extends State<AudioSettingsScreen> {
  PlaybackSettings _settings = const PlaybackSettings();
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final s = await PlaybackSettings.load();
    if (!mounted) return;
    setState(() {
      _settings = s;
      _loading = false;
    });
  }

  Future<void> _update(PlaybackSettings next) async {
    setState(() => _settings = next);
    await next.save();
  }

  Future<void> _syncLoudnessToActiveMedia3(PlaybackSettings next) async {
    final activeItem = MiniAudioPlayerService.instance.state.value?.item;
    final lastKey = AudioLoudnessService.instance.lastMedia3Applied.value?.cacheKey;
    if (activeItem != null) {
      final info = await AudioLoudnessService.instance.resolveForMedia3(
        activeItem,
        next,
        triggerAutoScan: false,
      );
      await Media3AudioService.instance.setLoudnessGain(info.appliedGainDb);
    } else if (lastKey != null && lastKey.isNotEmpty) {
      final prev = AudioLoudnessService.instance.lastMedia3Applied.value;
      if (!next.loudnessEnabled || next.loudnessMode == AudioLoudnessMode.off) {
        AudioLoudnessService.instance.lastMedia3Applied.value = AudioLoudnessAppliedInfo(
          cacheKey: lastKey,
          enabled: false,
          mode: next.loudnessMode,
          targetLufs: next.loudnessTargetLufs,
          source: 'off',
        );
        await Media3AudioService.instance.setLoudnessGain(0.0);
      } else if (prev?.measuredLufs != null && prev?.truePeakDbtp != null) {
        final measured = prev!.measuredLufs!;
        final rawGain = next.loudnessTargetLufs - measured;
        double applied = rawGain;
        if (next.loudnessPreventClipping && prev.truePeakDbtp!.isFinite) {
          final maxSafe = -prev.truePeakDbtp! - 1.0;
          if (applied > maxSafe) applied = maxSafe;
        }
        applied = applied.clamp(-24.0, 18.0).toDouble();
        AudioLoudnessService.instance.lastMedia3Applied.value = AudioLoudnessAppliedInfo(
          cacheKey: lastKey,
          enabled: true,
          mode: next.loudnessMode,
          targetLufs: next.loudnessTargetLufs,
          measuredLufs: measured,
          truePeakDbtp: prev.truePeakDbtp,
          lra: prev.lra,
          rawGainDb: rawGain,
          appliedGainDb: applied,
          clippingLimited: next.loudnessPreventClipping && (rawGain - applied).abs() > 0.05,
          source: prev.source,
        );
        await Media3AudioService.instance.setLoudnessGain(applied);
      }
    }
  }

  Future<void> _pickIntOption({
    required String title,
    required List<int> options,
    required int current,
    required String unit,
    required Future<void> Function(int) onSelected,
  }) async {
    final picked = await showDialog<int>(
      context: context,
      builder: (ctx) => SimpleDialog(
        title: Text(title),
        children: options
            .map(
              (v) => SimpleDialogOption(
                onPressed: () => Navigator.pop(ctx, v),
                child: Row(
                  children: [
                    Expanded(child: Text('$v $unit')),
                    if (v == current)
                      Icon(
                        Icons.check,
                        size: 18,
                        color: Theme.of(context).colorScheme.primary,
                      ),
                  ],
                ),
              ),
            )
            .toList(),
      ),
    );
    if (picked != null) {
      await onSelected(picked);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('音频设置')),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: const EdgeInsets.all(16),
              children: [
                Card(
                  child: Column(
                    children: [
                      SwitchListTile(
                        secondary: const Icon(Icons.headphones_rounded),
                        title: const Text('音频后台播放'),
                        subtitle: const Text('退至桌面或退出播放页时保持音乐继续播放'),
                        value: _settings.audioBackgroundPlayback,
                        onChanged: (v) => _update(
                          _settings.copyWith(audioBackgroundPlayback: v),
                        ),
                      ),
                      const Divider(height: 1),
                      SwitchListTile(
                        secondary: const Icon(Icons.history_rounded),
                        title: const Text('记忆音频播放进度'),
                        subtitle: const Text('下次打开同一首歌时从上次位置续播'),
                        value: _settings.rememberAudioPosition,
                        onChanged: (v) => _update(
                          _settings.copyWith(rememberAudioPosition: v),
                        ),
                      ),
                      const Divider(height: 1),
                      SwitchListTile(
                        secondary: const Icon(Icons.skip_next_rounded),
                        title: const Text('Gapless 无缝切歌'),
                        subtitle: const Text('预队列下一首，由 ExoPlayer 原生采样级无缝衔接'),
                        value: _settings.audioGaplessEnabled,
                        onChanged: (v) async {
                          await _update(_settings.copyWith(audioGaplessEnabled: v));
                          await Media3AudioService.instance.configurePlaybackOptions(
                            gaplessEnabled: v,
                          );
                        },
                      ),
                      const Divider(height: 1),
                      ListTile(
                        leading: const Icon(Icons.tune_rounded),
                        title: const Text('交叉淡入淡出（Crossfade）'),
                        subtitle: Text(
                          _settings.audioCrossfadeMs == 0
                              ? '关闭（推荐，保留纯净 Gapless）'
                              : '${(_settings.audioCrossfadeMs / 1000).toStringAsFixed(1)} 秒（等功率 sin/cos 叠加淡化）',
                        ),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () => _pickIntOption(
                          title: '选择交叉淡入淡出时长',
                          options: PlaybackSettings.audioCrossfadeOptionsMs,
                          current: _settings.audioCrossfadeMs,
                          unit: 'ms',
                          onSelected: (v) async {
                            await _update(_settings.copyWith(audioCrossfadeMs: v));
                            await Media3AudioService.instance.configurePlaybackOptions(
                              crossfadeMs: v,
                            );
                          },
                        ),
                      ),
                      const Divider(height: 1),
                      ListTile(
                        leading: const Icon(Icons.blur_on_rounded),
                        title: const Text('播放 / 暂停微淡入淡出'),
                        subtitle: Text(
                          _settings.audioFadeOnPlayPauseMs == 0
                              ? '关闭'
                              : '${_settings.audioFadeOnPlayPauseMs} ms（防止启停爆音）',
                        ),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () => _pickIntOption(
                          title: '选择播放 / 暂停淡化时长',
                          options: PlaybackSettings.audioFadeOptionsMs,
                          current: _settings.audioFadeOnPlayPauseMs,
                          unit: 'ms',
                          onSelected: (v) async {
                            await _update(
                              _settings.copyWith(audioFadeOnPlayPauseMs: v),
                            );
                            await Media3AudioService.instance.configurePlaybackOptions(
                              fadeOnPlayPauseMs: v,
                            );
                          },
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 14),
                Card(
                  child: Column(
                    children: [
                      SwitchListTile(
                        secondary: const Icon(Icons.graphic_eq_rounded),
                        title: const Text('音频响度标准化（不改原文件）'),
                        subtitle: const Text('读取 App 内置响度缓存，保持原始文件哈希不变'),
                        value: _settings.loudnessEnabled,
                        onChanged: (v) async {
                          final next = _settings.copyWith(loudnessEnabled: v);
                          await _update(next);
                          await _syncLoudnessToActiveMedia3(next);
                        },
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
                                    onPressed: () =>
                                        Navigator.pop(ctx, AudioLoudnessMode.track),
                                    child: const Text('单曲模式（推荐随机播放）'),
                                  ),
                                  SimpleDialogOption(
                                    onPressed: () =>
                                        Navigator.pop(ctx, AudioLoudnessMode.album),
                                    child: const Text('专辑模式（按目录聚合均值）'),
                                  ),
                                ],
                              ),
                            );
                            if (picked != null) {
                              final next = _settings.copyWith(loudnessMode: picked);
                              await _update(next);
                              AudioLoudnessService.instance.notifyDisplayChanged();
                              await _syncLoudnessToActiveMedia3(next);
                            }
                          },
                        ),
                        const Divider(height: 1),
                        ListTile(
                          leading: const Icon(Icons.speed_rounded),
                          title: const Text('目标响度'),
                          subtitle: Text(
                            '${_settings.loudnessTargetLufs.toStringAsFixed(0)} LUFS',
                          ),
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
                              final next = _settings.copyWith(loudnessTargetLufs: picked);
                              await _update(next);
                              await _syncLoudnessToActiveMedia3(next);
                            }
                          },
                        ),
                        const Divider(height: 1),
                        SwitchListTile(
                          secondary: const Icon(Icons.shield_outlined),
                          title: const Text('真峰值防削波保护'),
                          subtitle: const Text('限制最大拉高幅度，预留 1.0 dBTP 防爆音余量'),
                          value: _settings.loudnessPreventClipping,
                          onChanged: (v) async {
                            final next = _settings.copyWith(loudnessPreventClipping: v);
                            await _update(next);
                            await _syncLoudnessToActiveMedia3(next);
                          },
                        ),
                        const Divider(height: 1),
                        SwitchListTile(
                          secondary: const Icon(Icons.auto_awesome_outlined),
                          title: const Text('播放未扫描曲目时后台补扫'),
                          subtitle: const Text('首次播放结束后供下次切歌直接命中'),
                          value: _settings.loudnessAutoScanOnPlay,
                          onChanged: (v) => _update(
                            _settings.copyWith(loudnessAutoScanOnPlay: v),
                          ),
                        ),
                      ],
                      const Divider(height: 1),
                      ListTile(
                        leading: const Icon(Icons.playlist_play_rounded),
                        title: const Text('手动扫描并发数'),
                        subtitle: Text(
                          '当前 ${_settings.loudnessScanConcurrency} 路并发（默认 4）',
                        ),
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
                  ),
                ),
                const SizedBox(height: 14),
                Card(
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(16, 12, 16, 10),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text(
                          '歌词排版（默认）',
                          style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
                        ),
                        const SizedBox(height: 6),
                        Text('字体大小：${_settings.lyricsFontSize.toStringAsFixed(0)} px'),
                        Slider(
                          value: _settings.lyricsFontSize,
                          min: 16,
                          max: 38,
                          divisions: 22,
                          onChanged: (v) =>
                              _update(_settings.copyWith(lyricsFontSize: v)),
                        ),
                        Text('行高：${_settings.lyricsLineHeight.toStringAsFixed(2)}'),
                        Slider(
                          value: _settings.lyricsLineHeight,
                          min: 1.0,
                          max: 2.0,
                          divisions: 20,
                          onChanged: (v) =>
                              _update(_settings.copyWith(lyricsLineHeight: v)),
                        ),
                        Text('字间距：${_settings.lyricsLetterSpacing.toStringAsFixed(1)}'),
                        Slider(
                          value: _settings.lyricsLetterSpacing,
                          min: -1.0,
                          max: 4.0,
                          divisions: 50,
                          onChanged: (v) =>
                              _update(_settings.copyWith(lyricsLetterSpacing: v)),
                        ),
                        Text('行间距：${_settings.lyricsLineSpacing.toStringAsFixed(0)} px'),
                        Slider(
                          value: _settings.lyricsLineSpacing,
                          min: 2,
                          max: 28,
                          divisions: 26,
                          onChanged: (v) =>
                              _update(_settings.copyWith(lyricsLineSpacing: v)),
                        ),
                        SwitchListTile(
                          contentPadding: EdgeInsets.zero,
                          title: const Text('歌词居中对齐'),
                          value: _settings.lyricsCenterAlign,
                          onChanged: (v) =>
                              _update(_settings.copyWith(lyricsCenterAlign: v)),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
    );
  }
}
