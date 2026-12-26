import 'dart:convert';
import '../services/app_database.dart';

/// SMB connection and native libsmb2/FFmpeg AVIO tuning.
/// Legacy experimental keys are accepted during migration, but are no longer
/// written because the JNI backend is now the only SMB transport.
class SmbSettings {
  static const _prefsKey = 'smb_settings_v1';

  final int timeoutSeconds;
  final int avioBlockKb;
  final int avioBufferKb;
  final int avioBucketMs;
  final int avioDiskCacheMb;

  const SmbSettings({
    this.timeoutSeconds = 30,
    this.avioBlockKb = 512,
    this.avioBufferKb = 128,
    this.avioBucketMs = 1000,
    this.avioDiskCacheMb = 128,
  });

  SmbSettings copyWith({
    int? timeoutSeconds,
    int? avioBlockKb,
    int? avioBufferKb,
    int? avioBucketMs,
    int? avioDiskCacheMb,
  }) {
    return SmbSettings(
      timeoutSeconds: timeoutSeconds ?? this.timeoutSeconds,
      avioBlockKb: (avioBlockKb ?? this.avioBlockKb).clamp(256, 1024).toInt(),
      avioBufferKb: (avioBufferKb ?? this.avioBufferKb).clamp(64, 256).toInt(),
      avioBucketMs: (avioBucketMs ?? this.avioBucketMs).clamp(250, 5000).toInt(),
      avioDiskCacheMb: (avioDiskCacheMb ?? this.avioDiskCacheMb).clamp(16, 1024).toInt(),
    );
  }

  Map<String, dynamic> toJson() => {
        'timeoutSeconds': timeoutSeconds,
        'avioBlockKb': avioBlockKb,
        'avioBufferKb': avioBufferKb,
        'avioBucketMs': avioBucketMs,
        'avioDiskCacheMb': avioDiskCacheMb,
      };

  factory SmbSettings.fromJson(Map<String, dynamic> json) {
    int readInt(String current, String legacy, int fallback, int minValue, int maxValue) {
      final value = (json[current] ?? json[legacy]) as num?;
      return (value?.toInt() ?? fallback).clamp(minValue, maxValue).toInt();
    }

    return SmbSettings(
      timeoutSeconds: (json['timeoutSeconds'] as num?)?.toInt() ?? 30,
      avioBlockKb: readInt('avioBlockKb', 'expLibsmb2AvioBlockKb', 512, 256, 1024),
      avioBufferKb: readInt('avioBufferKb', 'expLibsmb2AvioBufferKb', 128, 64, 256),
      avioBucketMs: readInt('avioBucketMs', 'expLibsmb2AvioBucketMs', 1000, 250, 5000),
      avioDiskCacheMb: readInt('avioDiskCacheMb', 'expLibsmb2AvioDiskCacheMb', 128, 16, 1024),
    );
  }

  static Future<SmbSettings> load() async {
    final raw = await AppDatabase.instance.getKv(_prefsKey);
    if (raw == null || raw.isEmpty) return const SmbSettings();
    try {
      return SmbSettings.fromJson(jsonDecode(raw) as Map<String, dynamic>);
    } catch (_) {
      return const SmbSettings();
    }
  }

  Future<void> save() async {
    await AppDatabase.instance.setKv(_prefsKey, jsonEncode(toJson()));
  }
}
