import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

enum ComicScaleAlgorithm {
  lanczos('Lanczos', FilterQuality.high),
  bicubic('Bicubic', FilterQuality.medium),
  bilinear('Bilinear', FilterQuality.low);

  final String label;
  final FilterQuality filterQuality;
  const ComicScaleAlgorithm(this.label, this.filterQuality);

  static ComicScaleAlgorithm fromName(String? name) {
    for (final v in ComicScaleAlgorithm.values) {
      if (v.name == name) return v;
    }
    return ComicScaleAlgorithm.lanczos;
  }
}

enum ComicSharpenFilter {
  standard('标准锐化 (十字增强)', [0, -1, 0, -1, 5, -1, 0, -1, 0]),
  strong('强力锐化 (八邻域边缘)', [-1, -1, -1, -1, 9, -1, -1, -1, -1]),
  detail('细节柔锐 (网点保留)', [0, -0.5, 0, -0.5, 3, -0.5, 0, -0.5, 0]);

  final String label;
  final List<num> kernel;
  const ComicSharpenFilter(this.label, this.kernel);

  static ComicSharpenFilter fromName(String? name) {
    for (final v in ComicSharpenFilter.values) {
      if (v.name == name) return v;
    }
    return ComicSharpenFilter.standard;
  }
}

class ComicSettings {
  static const _prefsKey = 'comic_settings_v2';
  static const List<int> cacheSizeOptionsMb = [32, 64, 128, 256, 512, 1024, 2048];

  final int verticalDividerPx; // 1..10
  final int slideshowSeconds; // 1..60
  final ComicScaleAlgorithm scaleAlgorithm;
  final int prefetchPages; // 1..15
  final int cacheSizeMb; // 32..2048, default 1024
  final bool sharpenEnabled;
  final ComicSharpenFilter sharpenFilter;
  final double sharpenStrength; // 0.1..2.0

  const ComicSettings({
    this.verticalDividerPx = 2,
    this.slideshowSeconds = 5,
    this.scaleAlgorithm = ComicScaleAlgorithm.lanczos,
    this.prefetchPages = 1,
    this.cacheSizeMb = 1024,
    this.sharpenEnabled = false,
    this.sharpenFilter = ComicSharpenFilter.standard,
    this.sharpenStrength = 0.6,
  });

  ComicSettings copyWith({
    int? verticalDividerPx,
    int? slideshowSeconds,
    ComicScaleAlgorithm? scaleAlgorithm,
    int? prefetchPages,
    int? cacheSizeMb,
    bool? sharpenEnabled,
    ComicSharpenFilter? sharpenFilter,
    double? sharpenStrength,
  }) {
    return ComicSettings(
      verticalDividerPx: (verticalDividerPx ?? this.verticalDividerPx).clamp(1, 10),
      slideshowSeconds: (slideshowSeconds ?? this.slideshowSeconds).clamp(1, 60),
      scaleAlgorithm: scaleAlgorithm ?? this.scaleAlgorithm,
      prefetchPages: (prefetchPages ?? this.prefetchPages).clamp(1, 15),
      cacheSizeMb: (cacheSizeMb ?? this.cacheSizeMb).clamp(32, 2048),
      sharpenEnabled: sharpenEnabled ?? this.sharpenEnabled,
      sharpenFilter: sharpenFilter ?? this.sharpenFilter,
      sharpenStrength: (sharpenStrength ?? this.sharpenStrength).clamp(0.1, 2.0),
    );
  }

  Map<String, dynamic> toJson() => {
        'verticalDividerPx': verticalDividerPx,
        'slideshowSeconds': slideshowSeconds,
        'scaleAlgorithm': scaleAlgorithm.name,
        'prefetchPages': prefetchPages,
        'cacheSizeMb': cacheSizeMb,
        'sharpenEnabled': sharpenEnabled,
        'sharpenFilter': sharpenFilter.name,
        'sharpenStrength': sharpenStrength,
      };

  factory ComicSettings.fromJson(Map<String, dynamic> json) {
    return ComicSettings(
      verticalDividerPx: ((json['verticalDividerPx'] as num?)?.toInt() ?? 2).clamp(1, 10),
      slideshowSeconds: ((json['slideshowSeconds'] as num?)?.toInt() ?? 5).clamp(1, 60),
      scaleAlgorithm: ComicScaleAlgorithm.fromName(json['scaleAlgorithm'] as String?),
      prefetchPages: ((json['prefetchPages'] as num?)?.toInt() ?? 1).clamp(1, 15),
      cacheSizeMb: ((json['cacheSizeMb'] as num?)?.toInt() ?? 1024).clamp(32, 2048),
      sharpenEnabled: json['sharpenEnabled'] as bool? ?? false,
      sharpenFilter: ComicSharpenFilter.fromName(json['sharpenFilter'] as String?),
      sharpenStrength: ((json['sharpenStrength'] as num?)?.toDouble() ?? 0.6).clamp(0.1, 2.0),
    );
  }

  static Future<ComicSettings> load() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_prefsKey);
    if (raw == null || raw.isEmpty) return const ComicSettings();
    try {
      return ComicSettings.fromJson(jsonDecode(raw) as Map<String, dynamic>);
    } catch (_) {
      return const ComicSettings();
    }
  }

  Future<void> save() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_prefsKey, jsonEncode(toJson()));
  }
}
