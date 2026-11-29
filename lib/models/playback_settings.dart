import 'dart:convert';
import 'package:shared_preferences/shared_preferences.dart';

class PlaybackSettings {
  static const _prefsKey = 'playback_settings_v2';
  static const List<int> bufferSizeOptionsMb = [
    0, 16, 32, 64, 128, 256, 512, 1024, 2048,
  ];

  final int cacheSeconds;
  final int bufferSizeMb;
  final bool stopBufferOnExit;
  final int thumbnailConcurrency;

  const PlaybackSettings({
    this.cacheSeconds = 15,
    this.bufferSizeMb = 1024,
    this.stopBufferOnExit = true,
    this.thumbnailConcurrency = 1,
  });

  PlaybackSettings copyWith({
    int? cacheSeconds,
    int? bufferSizeMb,
    bool? stopBufferOnExit,
    int? thumbnailConcurrency,
  }) {
    return PlaybackSettings(
      cacheSeconds: cacheSeconds ?? this.cacheSeconds,
      bufferSizeMb: bufferSizeMb ?? this.bufferSizeMb,
      stopBufferOnExit: stopBufferOnExit ?? this.stopBufferOnExit,
      thumbnailConcurrency: (thumbnailConcurrency ?? this.thumbnailConcurrency).clamp(1, 3),
    );
  }

  Map<String, dynamic> toJson() => {
        'cacheSeconds': cacheSeconds,
        'bufferSizeMb': bufferSizeMb,
        'stopBufferOnExit': stopBufferOnExit,
        'thumbnailConcurrency': thumbnailConcurrency,
      };

  factory PlaybackSettings.fromJson(Map<String, dynamic> json) {
    return PlaybackSettings(
      cacheSeconds: (json['cacheSeconds'] as num?)?.toInt() ?? 15,
      bufferSizeMb: (json['bufferSizeMb'] as num?)?.toInt() ?? 1024,
      stopBufferOnExit: json['stopBufferOnExit'] as bool? ?? true,
      thumbnailConcurrency: ((json['thumbnailConcurrency'] as num?)?.toInt() ?? 1).clamp(1, 3),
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
