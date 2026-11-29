import 'dart:convert';
import 'package:shared_preferences/shared_preferences.dart';

class PlaybackSettings {
  static const _prefsKey = 'playback_settings_v1';

  final int cacheSeconds;
  final int bufferSizeMb;
  final bool stopBufferOnExit;

  const PlaybackSettings({
    this.cacheSeconds = 15,
    this.bufferSizeMb = 32,
    this.stopBufferOnExit = true,
  });

  PlaybackSettings copyWith({
    int? cacheSeconds,
    int? bufferSizeMb,
    bool? stopBufferOnExit,
  }) {
    return PlaybackSettings(
      cacheSeconds: cacheSeconds ?? this.cacheSeconds,
      bufferSizeMb: bufferSizeMb ?? this.bufferSizeMb,
      stopBufferOnExit: stopBufferOnExit ?? this.stopBufferOnExit,
    );
  }

  Map<String, dynamic> toJson() => {
        'cacheSeconds': cacheSeconds,
        'bufferSizeMb': bufferSizeMb,
        'stopBufferOnExit': stopBufferOnExit,
      };

  factory PlaybackSettings.fromJson(Map<String, dynamic> json) {
    return PlaybackSettings(
      cacheSeconds: (json['cacheSeconds'] as num?)?.toInt() ?? 15,
      bufferSizeMb: (json['bufferSizeMb'] as num?)?.toInt() ?? 32,
      stopBufferOnExit: json['stopBufferOnExit'] as bool? ?? true,
    );
  }

  static Future<PlaybackSettings> load() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_prefsKey);
    if (raw == null || raw.isEmpty) return const PlaybackSettings();
    try {
      return PlaybackSettings.fromJson(jsonDecode(raw) as Map<String, dynamic>);
    } catch (_) {
      return const PlaybackSettings();
    }
  }

  Future<void> save() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_prefsKey, jsonEncode(toJson()));
  }
}
