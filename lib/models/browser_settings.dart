import 'dart:convert';
import 'package:shared_preferences/shared_preferences.dart';

class BrowserSettings {
  static const _prefsKey = 'browser_settings_v1';

  final double listThumbWidth; // 80..150, height = width * 9 / 16
  final double listVerticalPadding; // 0..16 px

  const BrowserSettings({
    this.listThumbWidth = 112.0,
    this.listVerticalPadding = 4.0,
  });

  double get listThumbHeight => listThumbWidth * 9.0 / 16.0;

  BrowserSettings copyWith({
    double? listThumbWidth,
    double? listVerticalPadding,
  }) {
    return BrowserSettings(
      listThumbWidth: (listThumbWidth ?? this.listThumbWidth).clamp(80.0, 150.0),
      listVerticalPadding:
          (listVerticalPadding ?? this.listVerticalPadding).clamp(0.0, 16.0),
    );
  }

  Map<String, dynamic> toJson() => {
        'listThumbWidth': listThumbWidth,
        'listVerticalPadding': listVerticalPadding,
      };

  factory BrowserSettings.fromJson(Map<String, dynamic> json) {
    return BrowserSettings(
      listThumbWidth:
          ((json['listThumbWidth'] as num?)?.toDouble() ?? 112.0).clamp(80.0, 150.0),
      listVerticalPadding:
          ((json['listVerticalPadding'] as num?)?.toDouble() ?? 4.0).clamp(0.0, 16.0),
    );
  }

  static Future<BrowserSettings> load() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_prefsKey);
    if (raw == null || raw.isEmpty) return const BrowserSettings();
    try {
      return BrowserSettings.fromJson(jsonDecode(raw) as Map<String, dynamic>);
    } catch (_) {
      return const BrowserSettings();
    }
  }

  Future<void> save() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_prefsKey, jsonEncode(toJson()));
  }
}
