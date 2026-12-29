import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';

import '../services/app_database.dart';
import '../services/media3_audio_service.dart';

/// Media3 原生 EQ 均衡器弹窗（低耦合独立组件）。
///
/// 通过 `Media3AudioService` 调用 Android `android.media.audiofx.Equalizer`，
/// 并将开关与各频段增益持久化在 `AppDatabase` (`audio_eq_v1`) 中。
class AudioEqualizerSheet extends StatefulWidget {
  const AudioEqualizerSheet({super.key});

  static const String _kvKey = 'audio_eq_v1';

  /// 启动或切歌后静默恢复已保存的 EQ 设置。
  static Future<void> restoreSavedSettings() async {
    try {
      final raw = await AppDatabase.instance.getKv(_kvKey);
      if (raw == null || raw.isEmpty) return;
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

  @override
  void initState() {
    super.initState();
    _loadInfo();
  }

  Future<void> _loadInfo() async {
    final info = await Media3AudioService.instance.getEqualizerInfo();
    if (!mounted) return;
    setState(() {
      _supported = info.supported;
      _enabled = info.enabled;
      _minMb = info.minBandLevelMb;
      _maxMb = info.maxBandLevelMb;
      _bands = info.bands;
      _presets = info.presets;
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

  String _fmtFreq(int hz) {
    if (hz >= 1000) {
      final k = hz / 1000.0;
      return k == k.roundToDouble() ? '${k.toInt()}kHz' : '${k.toStringAsFixed(1)}kHz';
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
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(18, 16, 18, 20),
        child: _loading
            ? const SizedBox(
                height: 160,
                child: Center(child: CircularProgressIndicator()),
              )
            : Column(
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
                  if (!_supported)
                    const Padding(
                      padding: EdgeInsets.symmetric(vertical: 28),
                      child: Center(
                        child: Text(
                          '当前音频会话或设备不支持系统均衡器，请先开始播放音乐后再打开。',
                          style: TextStyle(color: Colors.white70),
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
                          separatorBuilder: (_, __) => const SizedBox(width: 8),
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
                    const SizedBox(height: 14),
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
    );
  }
}
