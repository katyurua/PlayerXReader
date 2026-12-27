import 'package:flutter/material.dart';

import 'app_database.dart';

enum AppThemeMode {
  system,
  light,
  dark,
  oled;

  ThemeMode get flutterThemeMode {
    switch (this) {
      case AppThemeMode.system:
        return ThemeMode.system;
      case AppThemeMode.light:
        return ThemeMode.light;
      case AppThemeMode.dark:
      case AppThemeMode.oled:
        return ThemeMode.dark;
    }
  }

  static AppThemeMode fromName(String? name) {
    for (final v in AppThemeMode.values) {
      if (v.name == name) return v;
    }
    return AppThemeMode.dark;
  }
}

enum AppAccentColor {
  blue(Color(0xFF4F8EF7)),
  indigo(Color(0xFF6366F1)),
  purple(Color(0xFFA855F7)),
  pink(Color(0xFFEC4899)),
  rose(Color(0xFFF43F5E)),
  orange(Color(0xFFF97316)),
  green(Color(0xFF10B981)),
  teal(Color(0xFF14B8A6));

  final Color seedColor;
  const AppAccentColor(this.seedColor);

  static AppAccentColor fromName(String? name) {
    for (final v in AppAccentColor.values) {
      if (v.name == name) return v;
    }
    return AppAccentColor.blue;
  }
}

class AppThemeState {
  final AppThemeMode mode;
  final AppAccentColor accent;

  const AppThemeState({
    this.mode = AppThemeMode.dark,
    this.accent = AppAccentColor.blue,
  });

  bool get isOled => mode == AppThemeMode.oled;

  AppThemeState copyWith({
    AppThemeMode? mode,
    AppAccentColor? accent,
  }) =>
      AppThemeState(
        mode: mode ?? this.mode,
        accent: accent ?? this.accent,
      );
}

/// 应用主题与外观管理服务：支持跟随系统、浅色、深色、OLED 纯黑及 8 种主题色实时切换。
class ThemeService {
  ThemeService._();
  static final ThemeService instance = ThemeService._();

  static const _modeKvKey = 'app_theme_mode_v1';
  static const _accentKvKey = 'app_theme_accent_v1';

  final ValueNotifier<AppThemeState> themeNotifier =
      ValueNotifier<AppThemeState>(const AppThemeState());

  AppThemeState get current => themeNotifier.value;

  Future<void> load() async {
    final results = await Future.wait([
      AppDatabase.instance.getKv(_modeKvKey),
      AppDatabase.instance.getKv(_accentKvKey),
    ]);
    final mode = AppThemeMode.fromName(results[0]);
    final accent = AppAccentColor.fromName(results[1]);
    themeNotifier.value = AppThemeState(mode: mode, accent: accent);
  }

  Future<void> setMode(AppThemeMode next) async {
    if (themeNotifier.value.mode == next) return;
    themeNotifier.value = themeNotifier.value.copyWith(mode: next);
    await AppDatabase.instance.setKv(_modeKvKey, next.name);
  }

  Future<void> setAccent(AppAccentColor next) async {
    if (themeNotifier.value.accent == next) return;
    themeNotifier.value = themeNotifier.value.copyWith(accent: next);
    await AppDatabase.instance.setKv(_accentKvKey, next.name);
  }

  ThemeData buildLightTheme(AppAccentColor accent) {
    final scheme = ColorScheme.fromSeed(
      seedColor: accent.seedColor,
      brightness: Brightness.light,
    );
    return ThemeData(
      useMaterial3: true,
      brightness: Brightness.light,
      colorScheme: scheme,
      scaffoldBackgroundColor: scheme.surfaceContainerLowest,
      cardColor: scheme.surface,
      appBarTheme: AppBarTheme(
        backgroundColor: scheme.surfaceContainerLowest,
        foregroundColor: scheme.onSurface,
        elevation: 0,
        scrolledUnderElevation: 0.5,
      ),
      navigationBarTheme: NavigationBarThemeData(
        backgroundColor: scheme.surfaceContainer,
        indicatorColor: scheme.secondaryContainer,
      ),
      bottomSheetTheme: BottomSheetThemeData(
        backgroundColor: scheme.surface,
      ),
    );
  }

  ThemeData buildDarkTheme(AppAccentColor accent, {bool oled = false}) {
    final baseScheme = ColorScheme.fromSeed(
      seedColor: accent.seedColor,
      brightness: Brightness.dark,
    );

    if (oled) {
      final oledScheme = baseScheme.copyWith(
        surface: Colors.black,
        surfaceContainerLowest: Colors.black,
        surfaceContainerLow: const Color(0xFF06070A),
        surfaceContainer: const Color(0xFF08090D),
        surfaceContainerHigh: const Color(0xFF0F1117),
        surfaceContainerHighest: const Color(0xFF171922),
      );
      return ThemeData(
        useMaterial3: true,
        brightness: Brightness.dark,
        colorScheme: oledScheme,
        scaffoldBackgroundColor: Colors.black,
        canvasColor: Colors.black,
        cardColor: const Color(0xFF0B0C10),
        cardTheme: CardThemeData(
          color: const Color(0xFF0B0C10),
          elevation: 0,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
            side: BorderSide(
              color: Colors.white.withValues(alpha: 0.08),
              width: 0.6,
            ),
          ),
        ),
        appBarTheme: const AppBarTheme(
          backgroundColor: Colors.black,
          elevation: 0,
          scrolledUnderElevation: 0,
        ),
        navigationBarTheme: NavigationBarThemeData(
          backgroundColor: Colors.black,
          indicatorColor: oledScheme.secondaryContainer,
        ),
        bottomSheetTheme: const BottomSheetThemeData(
          backgroundColor: Color(0xFF0B0C10),
        ),
        dialogTheme: const DialogThemeData(
          backgroundColor: Color(0xFF0D0E14),
        ),
      );
    }

    return ThemeData(
      useMaterial3: true,
      brightness: Brightness.dark,
      colorScheme: baseScheme,
      scaffoldBackgroundColor: const Color(0xFF0E1015),
      cardColor: const Color(0xFF171A23),
      appBarTheme: const AppBarTheme(
        backgroundColor: Color(0xFF0E1015),
        elevation: 0,
      ),
      navigationBarTheme: NavigationBarThemeData(
        backgroundColor: baseScheme.surfaceContainer,
        indicatorColor: baseScheme.secondaryContainer,
      ),
    );
  }
}
