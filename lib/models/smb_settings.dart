import 'dart:convert';
import '../services/app_database.dart';

enum ExpProxyMode {
  isolateProxy,
  nativeProxy;

  static ExpProxyMode fromName(String? name) {
    for (final v in ExpProxyMode.values) {
      if (v.name == name) return v;
    }
    return ExpProxyMode.nativeProxy;
  }
}

class SmbSettings {
  static const _prefsKey = 'smb_settings_v1';

  final int workers;
  final int timeoutSeconds;
  final bool defaultSeal;
  final int blockSizeKb;
  final int readAheadBlocks;
  final bool expProxyOptEnabled;
  final ExpProxyMode expProxyMode;
  final bool expLibsmb2AvioEnabled;
  final bool expLibsmb2FsEnabled;
  final bool expLibsmb2StreamEnabled;
  final int expLibsmb2AvioBlockKb;
  final int expLibsmb2AvioBufferKb;
  final int expLibsmb2AvioBucketMs;
  final int expLibsmb2AvioDiskCacheMb;

  const SmbSettings({
    this.workers = 4,
    this.timeoutSeconds = 30,
    this.defaultSeal = false,
    this.blockSizeKb = 128,
    this.readAheadBlocks = 2,
    this.expProxyOptEnabled = true,
    this.expProxyMode = ExpProxyMode.nativeProxy,
    this.expLibsmb2AvioEnabled = true,
    this.expLibsmb2FsEnabled = true,
    this.expLibsmb2StreamEnabled = false,
    this.expLibsmb2AvioBlockKb = 512,
    this.expLibsmb2AvioBufferKb = 128,
    this.expLibsmb2AvioBucketMs = 1000,
    this.expLibsmb2AvioDiskCacheMb = 128,
  });

  SmbSettings copyWith({
    int? workers,
    int? timeoutSeconds,
    bool? defaultSeal,
    int? blockSizeKb,
    int? readAheadBlocks,
    bool? expProxyOptEnabled,
    ExpProxyMode? expProxyMode,
    bool? expLibsmb2AvioEnabled,
    bool? expLibsmb2FsEnabled,
    bool? expLibsmb2StreamEnabled,
    int? expLibsmb2AvioBlockKb,
    int? expLibsmb2AvioBufferKb,
    int? expLibsmb2AvioBucketMs,
    int? expLibsmb2AvioDiskCacheMb,
  }) {
    return SmbSettings(
      workers: workers ?? this.workers,
      timeoutSeconds: timeoutSeconds ?? this.timeoutSeconds,
      defaultSeal: defaultSeal ?? this.defaultSeal,
      blockSizeKb: blockSizeKb ?? this.blockSizeKb,
      readAheadBlocks: readAheadBlocks ?? this.readAheadBlocks,
      expProxyOptEnabled: expProxyOptEnabled ?? this.expProxyOptEnabled,
      expProxyMode: expProxyMode ?? this.expProxyMode,
      expLibsmb2AvioEnabled:
          expLibsmb2AvioEnabled ?? this.expLibsmb2AvioEnabled,
      expLibsmb2FsEnabled: expLibsmb2FsEnabled ?? this.expLibsmb2FsEnabled,
      expLibsmb2StreamEnabled:
          expLibsmb2StreamEnabled ?? this.expLibsmb2StreamEnabled,
      expLibsmb2AvioBlockKb:
          (expLibsmb2AvioBlockKb ?? this.expLibsmb2AvioBlockKb).clamp(256, 1024),
      expLibsmb2AvioBufferKb:
          (expLibsmb2AvioBufferKb ?? this.expLibsmb2AvioBufferKb).clamp(64, 256),
      expLibsmb2AvioBucketMs:
          (expLibsmb2AvioBucketMs ?? this.expLibsmb2AvioBucketMs).clamp(250, 5000),
      expLibsmb2AvioDiskCacheMb:
          (expLibsmb2AvioDiskCacheMb ?? this.expLibsmb2AvioDiskCacheMb).clamp(16, 1024),
    );
  }

  Map<String, dynamic> toJson() => {
        'workers': workers,
        'timeoutSeconds': timeoutSeconds,
        'defaultSeal': defaultSeal,
        'blockSizeKb': blockSizeKb,
        'readAheadBlocks': readAheadBlocks,
        'expProxyOptEnabled': expProxyOptEnabled,
        'expProxyMode': expProxyMode.name,
        'expLibsmb2AvioEnabled': expLibsmb2AvioEnabled,
        'expLibsmb2FsEnabled': expLibsmb2FsEnabled,
        'expLibsmb2StreamEnabled': expLibsmb2StreamEnabled,
        'expLibsmb2AvioBlockKb': expLibsmb2AvioBlockKb,
        'expLibsmb2AvioBufferKb': expLibsmb2AvioBufferKb,
        'expLibsmb2AvioBucketMs': expLibsmb2AvioBucketMs,
        'expLibsmb2AvioDiskCacheMb': expLibsmb2AvioDiskCacheMb,
      };

  factory SmbSettings.fromJson(Map<String, dynamic> json) {
    return SmbSettings(
      workers: (json['workers'] as num?)?.toInt() ?? 4,
      timeoutSeconds: (json['timeoutSeconds'] as num?)?.toInt() ?? 30,
      defaultSeal: json['defaultSeal'] as bool? ?? false,
      blockSizeKb: (json['blockSizeKb'] as num?)?.toInt() ?? 128,
      readAheadBlocks: (json['readAheadBlocks'] as num?)?.toInt() ?? 2,
      expProxyOptEnabled: json['expProxyOptEnabled'] as bool? ?? true,
      expProxyMode: ExpProxyMode.fromName(json['expProxyMode'] as String?),
      expLibsmb2AvioEnabled: json['expLibsmb2AvioEnabled'] as bool? ?? true,
      expLibsmb2FsEnabled: json['expLibsmb2FsEnabled'] as bool? ?? true,
      expLibsmb2StreamEnabled: json['expLibsmb2StreamEnabled'] as bool? ?? false,
      expLibsmb2AvioBlockKb:
          ((json['expLibsmb2AvioBlockKb'] as num?)?.toInt() ?? 512).clamp(256, 1024),
      expLibsmb2AvioBufferKb:
          ((json['expLibsmb2AvioBufferKb'] as num?)?.toInt() ?? 128).clamp(64, 256),
      expLibsmb2AvioBucketMs:
          ((json['expLibsmb2AvioBucketMs'] as num?)?.toInt() ?? 1000).clamp(250, 5000),
      expLibsmb2AvioDiskCacheMb:
          ((json['expLibsmb2AvioDiskCacheMb'] as num?)?.toInt() ?? 128).clamp(16, 1024),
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
