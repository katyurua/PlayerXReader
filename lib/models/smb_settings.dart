import 'dart:convert';
import '../services/app_database.dart';

enum ExpProxyMode {
  isolateProxy,
  nativeProxy;

  static ExpProxyMode fromName(String? name) {
    for (final v in ExpProxyMode.values) {
      if (v.name == name) return v;
    }
    return ExpProxyMode.isolateProxy;
  }
}

class SmbSettings {
  static const _prefsKey = 'smb_settings_v1';

  final int workers;
  final int timeoutSeconds;
  final bool defaultSeal;
  final int blockSizeKb;
  final int readAheadBlocks;
  final bool expNativeSmbEnabled;
  final bool expProxyOptEnabled;
  final ExpProxyMode expProxyMode;

  const SmbSettings({
    this.workers = 4,
    this.timeoutSeconds = 30,
    this.defaultSeal = false,
    this.blockSizeKb = 128,
    this.readAheadBlocks = 2,
    this.expNativeSmbEnabled = false,
    this.expProxyOptEnabled = false,
    this.expProxyMode = ExpProxyMode.isolateProxy,
  });

  SmbSettings copyWith({
    int? workers,
    int? timeoutSeconds,
    bool? defaultSeal,
    int? blockSizeKb,
    int? readAheadBlocks,
    bool? expNativeSmbEnabled,
    bool? expProxyOptEnabled,
    ExpProxyMode? expProxyMode,
  }) {
    return SmbSettings(
      workers: workers ?? this.workers,
      timeoutSeconds: timeoutSeconds ?? this.timeoutSeconds,
      defaultSeal: defaultSeal ?? this.defaultSeal,
      blockSizeKb: blockSizeKb ?? this.blockSizeKb,
      readAheadBlocks: readAheadBlocks ?? this.readAheadBlocks,
      expNativeSmbEnabled: expNativeSmbEnabled ?? this.expNativeSmbEnabled,
      expProxyOptEnabled: expProxyOptEnabled ?? this.expProxyOptEnabled,
      expProxyMode: expProxyMode ?? this.expProxyMode,
    );
  }

  Map<String, dynamic> toJson() => {
        'workers': workers,
        'timeoutSeconds': timeoutSeconds,
        'defaultSeal': defaultSeal,
        'blockSizeKb': blockSizeKb,
        'readAheadBlocks': readAheadBlocks,
        'expNativeSmbEnabled': expNativeSmbEnabled,
        'expProxyOptEnabled': expProxyOptEnabled,
        'expProxyMode': expProxyMode.name,
      };

  factory SmbSettings.fromJson(Map<String, dynamic> json) {
    return SmbSettings(
      workers: (json['workers'] as num?)?.toInt() ?? 4,
      timeoutSeconds: (json['timeoutSeconds'] as num?)?.toInt() ?? 30,
      defaultSeal: json['defaultSeal'] as bool? ?? false,
      blockSizeKb: (json['blockSizeKb'] as num?)?.toInt() ?? 128,
      readAheadBlocks: (json['readAheadBlocks'] as num?)?.toInt() ?? 2,
      expNativeSmbEnabled: json['expNativeSmbEnabled'] as bool? ?? false,
      expProxyOptEnabled: json['expProxyOptEnabled'] as bool? ?? false,
      expProxyMode: ExpProxyMode.fromName(json['expProxyMode'] as String?),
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
