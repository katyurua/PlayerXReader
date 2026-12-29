import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../services/app_database.dart';
import '../services/app_logger.dart';
import '../services/eq_profile_parser.dart';
import '../services/media3_audio_service.dart';

/// Media3 EQ 均衡器弹窗（低耦合独立组件）。
///
/// - 系统图形均衡器：通过 `Media3AudioService` 调用 Android `android.media.audiofx.Equalizer`，
///   持久化在 `AppDatabase` (`audio_eq_v1`)。
/// - 参数化 EQ 配置导入：支持 EqualizerAPO ParametricEq 与 Wavelet GraphicEq（文件导入或文本粘贴），
///   由 ExoPlayer AudioSink 内置的 `ParametricEqAudioProcessor` 实时双精度 Biquad 处理，
///   持久化在 `AppDatabase` (`audio_eq_profile_v1`)。
class AudioEqualizerSheet extends StatefulWidget {
  const AudioEqualizerSheet({super.key});

  static const String _kvKey = 'audio_eq_v1';
  static const String _profileKvKey = 'audio_eq_profile_v1';
  static const MethodChannel _filePickerChannel =
      MethodChannel('com.katyurua.playerxreader/eq_file_picker');

  /// 启动或切歌后静默恢复已保存的 EQ 设置（含系统 EQ 与导入的参数化 EQ）。
  static Future<void> restoreSavedSettings() async {
    try {
      final raw = await AppDatabase.instance.getKv(_kvKey);
      if (raw != null && raw.isNotEmpty) {
        final map = jsonDecode(raw) as Map<String, dynamic>;
        final enabled = map['enabled'] == true;
        final bands = map['bands'];
        if (bands is Map) {
          for (final entry in bands.entries) {
            final idx = int.tryParse(entry.key.toString());
            final mb = (entry.value as num?)?.toInt();
            if (idx != null && mb != null) {
              await Media3AudioService.instance.setEqualizerBandLevel(idx, mb);
            }
          }
        }
        await Media3AudioService.instance.setEqualizerEnabled(enabled);
      }
    } catch (_) {}

    try {
      final rawProfile = await AppDatabase.instance.getKv(_profileKvKey);
      if (rawProfile != null && rawProfile.isNotEmpty) {
        final map = jsonDecode(rawProfile) as Map<String, dynamic>;
        final enabled = map['enabled'] == true;
        final profileJson = map['profile'];
        if (profileJson is Map) {
          final profile = EqProfile.fromJson(
            Map<String, dynamic>.from(profileJson),
          );
          await Media3AudioService.instance.setParametricEq(
            enabled: enabled,
            preampDb: profile.preampDb,
            filters: profile.filters.map((f) => f.toJson()).toList(),
          );
        }
      }
    } catch (_) {}
  }

  static Future<void> show(BuildContext context) {
    return showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: const Color(0xFF181A24),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
      ),
      builder: (_) => const AudioEqualizerSheet(),
    );
  }

  @override
  State<AudioEqualizerSheet> createState() => _AudioEqualizerSheetState();
}

class _AudioEqualizerSheetState extends State<AudioEqualizerSheet> {
  bool _loading = true;
  bool _supported = false;
  bool _enabled = false;
  int _minMb = -1500;
  int _maxMb = 1500;
  List<({int index, int centerFreqHz, int levelMb})> _bands = [];
  List<String> _presets = [];

  EqProfile? _importedProfile;
  bool _profileEnabled = false;
  String? _statusMessage;

  @override
  void initState() {
    super.initState();
    _loadInfo();
  }

  Future<void> _loadInfo() async {
    final info = await Media3AudioService.instance.getEqualizerInfo();
    EqProfile? savedProfile;
    bool savedProfileEnabled = false;
    try {
      final rawProfile =
          await AppDatabase.instance.getKv(AudioEqualizerSheet._profileKvKey);
      if (rawProfile != null && rawProfile.isNotEmpty) {
        final map = jsonDecode(rawProfile) as Map<String, dynamic>;
        savedProfileEnabled = map['enabled'] == true;
        final pj = map['profile'];
        if (pj is Map) {
          savedProfile = EqProfile.fromJson(Map<String, dynamic>.from(pj));
        }
      }
    } catch (_) {}
    if (!mounted) return;
    setState(() {
      _supported = info.supported;
      _enabled = info.enabled;
      _minMb = info.minBandLevelMb;
      _maxMb = info.maxBandLevelMb;
      _bands = info.bands;
      _presets = info.presets;
      _importedProfile = savedProfile;
      _profileEnabled = savedProfileEnabled;
      _loading = false;
    });
  }

  Future<void> _persist() async {
    final bandsMap = <String, int>{
      for (final b in _bands) '${b.index}': b.levelMb,
    };
    await AppDatabase.instance.setKv(
      AudioEqualizerSheet._kvKey,
      jsonEncode({'enabled': _enabled, 'bands': bandsMap}),
    );
  }

  Future<void> _persistProfile() async {
    final p = _importedProfile;
    if (p == null) {
      await AppDatabase.instance.setKv(AudioEqualizerSheet._profileKvKey, '');
      return;
    }
    await AppDatabase.instance.setKv(
      AudioEqualizerSheet._profileKvKey,
      jsonEncode({
        'enabled': _profileEnabled,
        'profile': p.toJson(),
      }),
    );
  }

  Future<void> _applyProfileToEngine(EqProfile? profile, bool enabled) async {
    if (profile == null) {
      await Media3AudioService.instance.clearParametricEq();
      return;
    }
    await Media3AudioService.instance.setParametricEq(
      enabled: enabled,
      preampDb: profile.preampDb,
      filters: profile.filters.map((f) => f.toJson()).toList(),
    );
  }

  Future<void> _importFromFile() async {
    if (!Platform.isAndroid) {
      setState(() => _statusMessage = '当前平台暂不支持文件选择导入，请使用粘贴导入。');
      return;
    }
    try {
      final res = await AudioEqualizerSheet._filePickerChannel
          .invokeMethod<Map<dynamic, dynamic>>('pickTextFile');
      if (res == null) return;
      final name = (res['name'] as String?) ?? '导入的 EQ';
      final content = (res['content'] as String?) ?? '';
      _parseAndApply(content, name: name);
    } catch (e) {
      AppLogger.instance.log('EQ', '选择 EQ 文件失败: $e');
      if (!mounted) return;
      setState(() => _statusMessage = '读取文件失败：$e');
    }
  }

  Future<void> _importFromPaste() async {
    final controller = TextEditingController();
    final nameController = TextEditingController(text: '粘贴的 EQ');
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: const Color(0xFF1E202C),
        title: const Text(
          '粘贴 EQ 配置文本',
          style: TextStyle(color: Colors.white, fontSize: 16),
        ),
        content: SizedBox(
          width: double.maxFinite,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: nameController,
                style: const TextStyle(color: Colors.white, fontSize: 13),
                decoration: const InputDecoration(
                  labelText: '配置名称',
                  labelStyle: TextStyle(color: Colors.white70),
                  isDense: true,
                ),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: controller,
                maxLines: 8,
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 12,
                  fontFamily: 'monospace',
                ),
                decoration: const InputDecoration(
                  hintText:
                      '支持 EqualizerAPO ParametricEq (Preamp / Filter N: ON ...) 或 Wavelet GraphicEQ:',
                  hintStyle: TextStyle(color: Colors.white38, fontSize: 11.5),
                  border: OutlineInputBorder(),
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('解析并应用'),
          ),
        ],
      ),
    );
    final raw = controller.text;
    final name = nameController.text.trim().isEmpty
        ? '粘贴的 EQ'
        : nameController.text.trim();
    controller.dispose();
    nameController.dispose();
    if (confirmed == true) {
      _parseAndApply(raw, name: name);
    }
  }

  void _parseAndApply(String rawText, {required String name}) {
    final profile = EqProfileParser.parse(rawText, name: name);
    if (profile == null) {
      setState(() {
        _statusMessage = '无法识别配置格式，请确认是 EqualizerAPO 或 Wavelet GraphicEq 文本。';
      });
      return;
    }
    setState(() {
      _importedProfile = profile;
      _profileEnabled = true;
      _statusMessage =
          '已导入 ${profile.format}：${profile.filters.length} 段滤波，Preamp ${profile.preampDb.toStringAsFixed(2)} dB';
    });
    unawaited(_applyProfileToEngine(profile, true));
    unawaited(_persistProfile());
  }

  void _clearProfile() {
    setState(() {
      _importedProfile = null;
      _profileEnabled = false;
      _statusMessage = '已清除导入的 EQ 配置';
    });
    unawaited(_applyProfileToEngine(null, false));
    unawaited(_persistProfile());
  }

  String _fmtFreq(int hz) {
    if (hz >= 1000) {
      final k = hz / 1000.0;
      return k == k.roundToDouble()
          ? '${k.toInt()}kHz'
          : '${k.toStringAsFixed(1)}kHz';
    }
    return '${hz}Hz';
  }

  String _fmtDb(int mb) {
    final db = mb / 100.0;
    final sign = db > 0 ? '+' : '';
    return '$sign${db.toStringAsFixed(1)} dB';
  }

  @override
  Widget build(BuildContext context) {
    final maxH = MediaQuery.of(context).size.height * 0.85;
    return SafeArea(
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: maxH),
        child: _loading
            ? const SizedBox(
                height: 160,
                child: Center(child: CircularProgressIndicator()),
              )
            : SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(18, 16, 18, 20),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        const Icon(Icons.equalizer_rounded, color: Colors.white),
                        const SizedBox(width: 8),
                        const Text(
                          '均衡器 (EQ)',
                          style: TextStyle(
                            color: Colors.white,
                            fontSize: 16,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        const Spacer(),
                        TextButton(
                          onPressed: !_supported
                              ? null
                              : () async {
                                  final info = await Media3AudioService.instance
                                      .resetEqualizer();
                                  if (!mounted) return;
                                  setState(() {
                                    _bands = info.bands;
                                  });
                                  unawaited(_persist());
                                },
                          child: const Text('重置'),
                        ),
                        Switch(
                          value: _enabled,
                          onChanged: !_supported
                              ? null
                              : (v) {
                                  setState(() => _enabled = v);
                                  unawaited(
                                    Media3AudioService.instance
                                        .setEqualizerEnabled(v),
                                  );
                                  unawaited(_persist());
                                },
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    _buildImportedProfileCard(),
                    const SizedBox(height: 14),
                    const Text(
                      '系统图形均衡器',
                      style: TextStyle(
                        color: Colors.white70,
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    if (!_supported)
                      const Padding(
                        padding: EdgeInsets.symmetric(vertical: 20),
                        child: Center(
                          child: Text(
                            '当前音频会话或设备不支持系统均衡器，请先开始播放音乐后再打开。导入的参数化 EQ 不受此限制，仍可实时生效。',
                            style: TextStyle(color: Colors.white70, fontSize: 12.5),
                          ),
                        ),
                      )
                    else ...[
                      if (_presets.isNotEmpty) ...[
                        const SizedBox(height: 8),
                        SizedBox(
                          height: 36,
                          child: ListView.separated(
                            scrollDirection: Axis.horizontal,
                            itemCount: _presets.length,
                            separatorBuilder: (_, __) =>
                                const SizedBox(width: 8),
                            itemBuilder: (_, i) => ActionChip(
                              label: Text(
                                _presets[i],
                                style: const TextStyle(fontSize: 12),
                              ),
                              onPressed: !_enabled
                                  ? null
                                  : () async {
                                      final info = await Media3AudioService
                                          .instance
                                          .setEqualizerPreset(i);
                                      if (!mounted) return;
                                      setState(() => _bands = info.bands);
                                      unawaited(_persist());
                                    },
                            ),
                          ),
                        ),
                      ],
                      const SizedBox(height: 12),
                      for (int i = 0; i < _bands.length; i++) ...[
                        Row(
                          children: [
                            SizedBox(
                              width: 58,
                              child: Text(
                                _fmtFreq(_bands[i].centerFreqHz),
                                style: const TextStyle(
                                  color: Colors.white70,
                                  fontSize: 12,
                                ),
                              ),
                            ),
                            Expanded(
                              child: Slider(
                                value: _bands[i].levelMb
                                    .clamp(_minMb, _maxMb)
                                    .toDouble(),
                                min: _minMb.toDouble(),
                                max: _maxMb.toDouble(),
                                onChanged: !_enabled
                                    ? null
                                    : (v) {
                                        final mb = v.round();
                                        final old = _bands[i];
                                        setState(() {
                                          _bands[i] = (
                                            index: old.index,
                                            centerFreqHz: old.centerFreqHz,
                                            levelMb: mb,
                                          );
                                        });
                                        unawaited(
                                          Media3AudioService.instance
                                              .setEqualizerBandLevel(
                                            old.index,
                                            mb,
                                          ),
                                        );
                                      },
                                onChangeEnd: (_) => unawaited(_persist()),
                              ),
                            ),
                            SizedBox(
                              width: 60,
                              child: Text(
                                _fmtDb(_bands[i].levelMb),
                                textAlign: TextAlign.end,
                                style: const TextStyle(
                                  color: Colors.white70,
                                  fontSize: 11.5,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ],
                    ],
                  ],
                ),
              ),
      ),
    );
  }

  Widget _buildImportedProfileCard() {
    final p = _importedProfile;
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: Colors.white.withOpacity(0.06),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: _profileEnabled && p != null
              ? const Color(0xFF6C8EFF).withOpacity(0.6)
              : Colors.white12,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(
                Icons.tune_rounded,
                color: Colors.white,
                size: 18,
              ),
              const SizedBox(width: 6),
              const Expanded(
                child: Text(
                  '导入 EQ 配置 (EqualizerAPO / Wavelet)',
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              if (p != null)
                Switch(
                  value: _profileEnabled,
                  onChanged: (v) {
                    setState(() => _profileEnabled = v);
                    unawaited(_applyProfileToEngine(p, v));
                    unawaited(_persistProfile());
                  },
                ),
            ],
          ),
          if (p != null) ...[
            const SizedBox(height: 6),
            Row(
              children: [
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                  decoration: BoxDecoration(
                    color: const Color(0xFF6C8EFF).withOpacity(0.22),
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Text(
                    p.format,
                    style: const TextStyle(
                      color: Color(0xFFB3C7FF),
                      fontSize: 10.5,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    p.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 12.5,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ),
                IconButton(
                  tooltip: '移除导入配置',
                  visualDensity: VisualDensity.compact,
                  onPressed: _clearProfile,
                  icon: const Icon(
                    Icons.delete_outline_rounded,
                    color: Colors.white60,
                    size: 18,
                  ),
                ),
              ],
            ),
            Text(
              '${p.filters.length} 段滤波 · Preamp ${p.preampDb >= 0 ? '+' : ''}${p.preampDb.toStringAsFixed(2)} dB · Media3 Biquad 实时处理',
              style: const TextStyle(color: Colors.white60, fontSize: 11.5),
            ),
          ] else
            const Padding(
              padding: EdgeInsets.only(top: 4),
              child: Text(
                '暂未导入配置。支持 .txt 文件导入或直接粘贴，将在 ExoPlayer 音频链路内实时生效。',
                style: TextStyle(color: Colors.white60, fontSize: 11.5),
              ),
            ),
          if (_statusMessage != null) ...[
            const SizedBox(height: 6),
            Text(
              _statusMessage!,
              style: const TextStyle(color: Color(0xFF9EC5FF), fontSize: 11.5),
            ),
          ],
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: _importFromFile,
                  icon: const Icon(Icons.folder_open_rounded, size: 16),
                  label: const Text('选择文件导入', style: TextStyle(fontSize: 12)),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: _importFromPaste,
                  icon: const Icon(Icons.content_paste_rounded, size: 16),
                  label: const Text('粘贴文本导入', style: TextStyle(fontSize: 12)),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
