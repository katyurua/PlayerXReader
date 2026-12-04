import 'package:flutter/material.dart';

import 'app_database.dart';

enum AppLanguageMode {
  system,
  zh,
  en;

  Locale? get locale {
    switch (this) {
      case AppLanguageMode.system:
        return null;
      case AppLanguageMode.zh:
        return const Locale('zh');
      case AppLanguageMode.en:
        return const Locale('en');
    }
  }

  static AppLanguageMode fromName(String? name) {
    for (final v in AppLanguageMode.values) {
      if (v.name == name) return v;
    }
    return AppLanguageMode.system;
  }
}

/// 应用多语言状态管理服务，支持跟随系统与实时热切换。
class LocaleService {
  LocaleService._();
  static final LocaleService instance = LocaleService._();

  static const _kvKey = 'app_locale_v1';

  final ValueNotifier<Locale?> localeNotifier = ValueNotifier<Locale?>(null);
  AppLanguageMode _mode = AppLanguageMode.system;

  AppLanguageMode get mode => _mode;

  Future<void> load() async {
    final saved = await AppDatabase.instance.getKv(_kvKey);
    _mode = AppLanguageMode.fromName(saved);
    localeNotifier.value = _mode.locale;
  }

  Future<void> setMode(AppLanguageMode next) async {
    _mode = next;
    localeNotifier.value = next.locale;
    await AppDatabase.instance.setKv(_kvKey, next.name);
  }
}
