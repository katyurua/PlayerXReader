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

class ComicSettings {
  static const _prefsKey = 'comic_settings_v1';

  final int verticalDividerPx; // 1..10
  final int slideshowSeconds; // 1..60
  final ComicScaleAlgorithm scaleAlgorithm;

  const ComicSettings({
    this.verticalDividerPx = 2,
    this.slideshowSeconds = 5,
    this.scaleAlgorithm = ComicScaleAlgorithm.lanczos,
  });

  ComicSettings copyWith({
    int? verticalDividerPx,
    int? slideshowSeconds,
    ComicScaleAlgorithm? scaleAlgorithm,
  }) {
    return ComicSettings(
      verticalDividerPx: (verticalDividerPx ?? this.verticalDividerPx).clamp(1, 10),
      slideshowSeconds: (slideshowSeconds ?? this.slideshowSeconds).clamp(1, 60),
      scaleAlgorithm: scaleAlgorithm ?? this.scaleAlgorithm,
    );
  }

  Map<String, dynamic> toJson() => {
        'verticalDividerPx': verticalDividerPx,
        'slideshowSeconds': slideshowSeconds,
        'scaleAlgorithm': scaleAlgorithm.name,
      };

  factory ComicSettings.fromJson(Map<String, dynamic> json) {
    return ComicSettings(
      verticalDividerPx: ((json['verticalDividerPx'] as num?)?.toInt() ?? 2).clamp(1, 10),
      slideshowSeconds: ((json['slideshowSeconds'] as num?)?.toInt() ?? 5).clamp(1, 60),
      scaleAlgorithm: ComicScaleAlgorithm.fromName(json['scaleAlgorithm'] as String?),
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
