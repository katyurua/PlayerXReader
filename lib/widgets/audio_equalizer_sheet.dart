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
///   可保存多个配置并一键快速切换，由 ExoPlayer AudioSink 内置的 `ParametricEqAudioProcessor`
///   实时双精度 Biquad 处理，持久化在 `AppDatabase` (`audio_eq_profile_v1`)。
class AudioEqualizerSheet extends StatefulWidget {
  const AudioEqualizerSheet({super.key});

  static const String _kvKey = 'audio_eq_v1';
  static const String _profileKvKey = 'audio_eq_profile_v1';
  static const MethodChannel _filePickerChannel =
      MethodChannel('com.katyurua.playerxreader/eq_file_picker');

  /// 解析持久化数据，兼容旧版单配置结构 (`profile`) 与新版多配置结构 (`profiles` + `activeIndex`)。
  static ({
    bool enabled,
    int activeIndex,
    List<EqProfile> profiles,
  }) _decodeProfileStore(String? raw) {
    if (raw == null || raw.isEmpty) {
      return (enabled: false, activeIndex: -1, profiles: <EqProfile>[]);
    }
    try {
      final map = jsonDecode(raw) as Map<String, dynamic>;
      final enabled = map['enabled'] == true;
      final list = <EqProfile>[];
      final rawList = map['profiles'];
      if (rawList is List) {
        for (final item in rawList) {
          if (item is Map) {
            list.add(EqProfile.fromJson(Map<String, dynamic>.from(item)));
          }
        }
      } else {
        final single = map['profile'];
        if (single is Map) {
          list.add(EqProfile.fromJson(Map<String, dynamic>.from(single)));
        }
      }
      int activeIdx = (map['activeIndex'] as num?)?.toInt() ?? 0;
      if (list.isEmpty) {
        activeIdx = -1;
      } else {
        activeIdx = activeIdx.clamp(0, list.length - 1);
      }
      return (enabled: enabled, activeIndex: activeIdx, profiles: list);
    } catch (_) {
      return (enabled: false, activeIndex: -1, profiles: <EqProfile>[]);
    }
  }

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
    } catch (e) {
      AppLogger.instance.log('AUDIO_EQUALIZER_SHEET', '捕获异常(L85): $e');
    }

    try {
      final rawProfile = await AppDatabase.instance.getKv(_profileKvKey);
      final store = _decodeProfileStore(rawProfile);
      if (store.activeIndex >= 0 && store.activeIndex < store.profiles.length) {
        final profile = store.profiles[store.activeIndex];
        await Media3AudioService.instance.setParametricEq(
          enabled: store.enabled,
          preampDb: profile.preampDb,
          filters: profile.filters.map((f) => f.toJson()).toList(),
        );
      }
    } catch (e) {
      AppLogger.instance.log('AUDIO_EQUALIZER_SHEET', '捕获异常(L98): $e');
    }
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

  List<EqProfile> _profiles = [];
  int _activeIndex = -1;
  bool _profileEnabled = false;
  String? _statusMessage;

  EqProfile? get _activeProfile =>
      (_activeIndex >= 0 && _activeIndex < _profiles.length)
          ? _profiles[_activeIndex]
          : null;

  @override
  void initState() {
    super.initState();
    _loadInfo();
  }

  Future<void> _loadInfo() async {
    final info = await Media3AudioService.instance.getEqualizerInfo();
    final rawProfile =
        await AppDatabase.instance.getKv(AudioEqualizerSheet._profileKvKey);
    final store = AudioEqualizerSheet._decodeProfileStore(rawProfile);
    if (!mounted) return;
    setState(() {
      _supported = info.supported;
      _enabled = info.enabled;
      _minMb = info.minBandLevelMb;
      _maxMb = info.maxBandLevelMb;
      _bands = info.bands;
      _presets = info.presets;
      _profiles = store.profiles;
      _activeIndex = store.activeIndex;
      _profileEnabled = store.enabled;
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

  Future<void> _persistProfiles() async {
    if (_profiles.isEmpty) {
      await AppDatabase.instance.setKv(AudioEqualizerSheet._profileKvKey, '');
      return;
    }
    await AppDatabase.instance.setKv(
      AudioEqualizerSheet._profileKvKey,
      jsonEncode({
        'enabled': _profileEnabled,
        'activeIndex': _activeIndex,
        'profiles': _profiles.map((p) => p.toJson()).toList(),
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

  void _selectProfile(int index) {
    if (index < 0 || index >= _profiles.length) return;
    final profile = _profiles[index];
    setState(() {
      _activeIndex = index;
      _profileEnabled = true;
      _statusMessage =
          '已切换至 ${profile.name}（${profile.format}，${profile.filters.length} 段滤波）';
    });
    unawaited(_applyProfileToEngine(profile, true));
    unawaited(_persistProfiles());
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
      final existingIdx = _profiles.indexWhere(
        (p) => p.name == profile.name && p.format == profile.format,
      );
      if (existingIdx >= 0) {
        _profiles[existingIdx] = profile;
        _activeIndex = existingIdx;
      } else {
        _profiles = [..._profiles, profile];
        _activeIndex = _profiles.length - 1;
      }
      _profileEnabled = true;
      _statusMessage =
          '已导入 ${profile.format}：${profile.filters.length} 段滤波，Preamp ${profile.preampDb.toStringAsFixed(2)} dB';
    });
    unawaited(_applyProfileToEngine(profile, true));
    unawaited(_persistProfiles());
  }

  void _removeActiveProfile() {
    if (_activeIndex < 0 || _activeIndex >= _profiles.length) return;
    final removedName = _profiles[_activeIndex].name;
    setState(() {
      _profiles.removeAt(_activeIndex);
      if (_profiles.isEmpty) {
        _activeIndex = -1;
        _profileEnabled = false;
        _statusMessage = '已移除 $removedName';
      } else {
        _activeIndex = _activeIndex.clamp(0, _profiles.length - 1);
        _statusMessage = '已移除 $removedName，当前使用 ${_profiles[_activeIndex].name}';
      }
    });
    final next = _activeProfile;
    unawaited(_applyProfileToEngine(next, _profileEnabled && next != null));
    unawaited(_persistProfiles());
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
    final active = _activeProfile;
    final title = _profiles.length > 1
        ? '导入 EQ 配置 (${_profiles.length})'
        : '导入 EQ 配置 (EqualizerAPO / Wavelet)';
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: Colors.white.withOpacity(0.06),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: _profileEnabled && active != null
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
              Expanded(
                child: Text(
                  title,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              if (active != null)
                Switch(
                  value: _profileEnabled,
                  onChanged: (v) {
                    setState(() => _profileEnabled = v);
                    unawaited(_applyProfileToEngine(active, v));
                    unawaited(_persistProfiles());
                  },
                ),
            ],
          ),
          if (_profiles.isNotEmpty) ...[
            const SizedBox(height: 6),
            SizedBox(
              height: 36,
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                itemCount: _profiles.length,
                separatorBuilder: (_, __) => const SizedBox(width: 8),
                itemBuilder: (_, i) {
                  final p = _profiles[i];
                  final selected = i == _activeIndex;
                  return ChoiceChip(
                    selected: selected,
                    showCheckmark: false,
                    label: Text(
                      p.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12,
                        color: selected ? Colors.white : Colors.white70,
                        fontWeight:
                            selected ? FontWeight.w600 : FontWeight.normal,
                      ),
                    ),
                    selectedColor: const Color(0xFF6C8EFF).withOpacity(0.35),
                    backgroundColor: Colors.white.withOpacity(0.06),
                    side: BorderSide(
                      color: selected
                          ? const Color(0xFF6C8EFF)
                          : Colors.white24,
                    ),
                    onSelected: (_) => _selectProfile(i),
                  );
                },
              ),
            ),
          ],
          if (active != null) ...[
            const SizedBox(height: 8),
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
                    active.format,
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
                    active.name,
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
                  tooltip: '移除当前配置',
                  visualDensity: VisualDensity.compact,
                  onPressed: _removeActiveProfile,
                  icon: const Icon(
                    Icons.delete_outline_rounded,
                    color: Colors.white60,
                    size: 18,
                  ),
                ),
              ],
            ),
            Text(
              '${active.filters.length} 段滤波 · Preamp ${active.preampDb >= 0 ? '+' : ''}${active.preampDb.toStringAsFixed(2)} dB · Media3 Biquad 实时处理',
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
