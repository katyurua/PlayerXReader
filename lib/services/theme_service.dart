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
    final borderColor = scheme.outlineVariant.withValues(alpha: 0.6);
    return ThemeData(
      useMaterial3: true,
      brightness: Brightness.light,
      colorScheme: scheme,
      scaffoldBackgroundColor: scheme.surfaceContainerLow,
      cardColor: scheme.surfaceContainerLowest,
      cardTheme: CardThemeData(
        color: scheme.surfaceContainerLowest,
        elevation: 0,
        clipBehavior: Clip.antiAlias,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: BorderSide(color: borderColor, width: 0.6),
        ),
      ),
      dividerTheme: DividerThemeData(
        color: borderColor,
        thickness: 0.6,
        space: 1,
      ),
      appBarTheme: AppBarTheme(
        backgroundColor: scheme.surfaceContainerLow,
        foregroundColor: scheme.onSurface,
        elevation: 0,
        scrolledUnderElevation: 0.5,
      ),
      navigationBarTheme: NavigationBarThemeData(
        backgroundColor: scheme.surfaceContainerLowest,
        indicatorColor: scheme.secondaryContainer,
        elevation: 0,
      ),
      bottomSheetTheme: BottomSheetThemeData(
        backgroundColor: scheme.surfaceContainerLowest,
        showDragHandle: true,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
        ),
      ),
      dialogTheme: DialogThemeData(
        backgroundColor: scheme.surfaceContainerLowest,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(16),
          side: BorderSide(color: borderColor, width: 0.6),
        ),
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
      final oledBorder = Colors.white.withValues(alpha: 0.08);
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
          clipBehavior: Clip.antiAlias,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
            side: BorderSide(color: oledBorder, width: 0.6),
          ),
        ),
        dividerTheme: DividerThemeData(
          color: oledBorder,
          thickness: 0.6,
          space: 1,
        ),
        appBarTheme: const AppBarTheme(
          backgroundColor: Colors.black,
          elevation: 0,
          scrolledUnderElevation: 0,
        ),
        navigationBarTheme: NavigationBarThemeData(
          backgroundColor: Colors.black,
          indicatorColor: oledScheme.secondaryContainer,
          elevation: 0,
        ),
        bottomSheetTheme: const BottomSheetThemeData(
          backgroundColor: Color(0xFF0B0C10),
          showDragHandle: true,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
          ),
        ),
        dialogTheme: DialogThemeData(
          backgroundColor: const Color(0xFF0D0E14),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(16),
            side: BorderSide(color: oledBorder, width: 0.6),
          ),
        ),
      );
    }

    final darkBorder = Colors.white.withValues(alpha: 0.07);
    return ThemeData(
      useMaterial3: true,
      brightness: Brightness.dark,
      colorScheme: baseScheme,
      scaffoldBackgroundColor: const Color(0xFF0E1015),
      cardColor: const Color(0xFF171A23),
      cardTheme: CardThemeData(
        color: const Color(0xFF171A23),
        elevation: 0,
        clipBehavior: Clip.antiAlias,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: BorderSide(color: darkBorder, width: 0.6),
        ),
      ),
      dividerTheme: DividerThemeData(
        color: darkBorder,
        thickness: 0.6,
        space: 1,
      ),
      appBarTheme: const AppBarTheme(
        backgroundColor: Color(0xFF0E1015),
        elevation: 0,
        scrolledUnderElevation: 0,
      ),
      navigationBarTheme: NavigationBarThemeData(
        backgroundColor: const Color(0xFF12151C),
        indicatorColor: baseScheme.secondaryContainer,
        elevation: 0,
      ),
      bottomSheetTheme: const BottomSheetThemeData(
        backgroundColor: Color(0xFF171A23),
        showDragHandle: true,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
        ),
      ),
      dialogTheme: DialogThemeData(
        backgroundColor: const Color(0xFF171A23),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(16),
          side: BorderSide(color: darkBorder, width: 0.6),
        ),
      ),
    );
  }
}
