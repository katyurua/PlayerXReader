import 'dart:convert';
import 'package:shared_preferences/shared_preferences.dart';

class SmbSettings {
  static const _prefsKey = 'smb_settings_v1';

  final int workers;
  final int timeoutSeconds;
  final bool defaultSeal;
  final int blockSizeKb;
  final int readAheadBlocks;

  const SmbSettings({
    this.workers = 4,
    this.timeoutSeconds = 30,
    this.defaultSeal = false,
    this.blockSizeKb = 128,
    this.readAheadBlocks = 2,
  });

  SmbSettings copyWith({
    int? workers,
    int? timeoutSeconds,
    bool? defaultSeal,
    int? blockSizeKb,
    int? readAheadBlocks,
  }) {
    return SmbSettings(
      workers: workers ?? this.workers,
      timeoutSeconds: timeoutSeconds ?? this.timeoutSeconds,
      defaultSeal: defaultSeal ?? this.defaultSeal,
      blockSizeKb: blockSizeKb ?? this.blockSizeKb,
      readAheadBlocks: readAheadBlocks ?? this.readAheadBlocks,
    );
  }

  Map<String, dynamic> toJson() => {
        'workers': workers,
        'timeoutSeconds': timeoutSeconds,
        'defaultSeal': defaultSeal,
        'blockSizeKb': blockSizeKb,
        'readAheadBlocks': readAheadBlocks,
      };

  factory SmbSettings.fromJson(Map<String, dynamic> json) {
    return SmbSettings(
      workers: (json['workers'] as num?)?.toInt() ?? 4,
      timeoutSeconds: (json['timeoutSeconds'] as num?)?.toInt() ?? 30,
      defaultSeal: json['defaultSeal'] as bool? ?? false,
      blockSizeKb: (json['blockSizeKb'] as num?)?.toInt() ?? 128,
      readAheadBlocks: (json['readAheadBlocks'] as num?)?.toInt() ?? 2,
    );
  }

  static Future<SmbSettings> load() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_prefsKey);
    if (raw == null || raw.isEmpty) return const SmbSettings();
    try {
      return SmbSettings.fromJson(jsonDecode(raw) as Map<String, dynamic>);
    } catch (_) {
      return const SmbSettings();
    }
  }

  Future<void> save() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_prefsKey, jsonEncode(toJson()));
  }
}
