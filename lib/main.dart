import 'package:flutter/material.dart';
import 'package:media_kit/media_kit.dart';

import 'l10n/generated/app_localizations.dart';
import 'screens/home_screen.dart';
import 'services/app_logger.dart';
import 'services/app_version_service.dart';
import 'models/browser_settings.dart';
import 'models/playback_settings.dart';
import 'services/locale_service.dart';
import 'services/theme_service.dart';
import 'services/thumbnail_service.dart';
import 'services/smb_stream_proxy.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  PaintingBinding.instance.imageCache.maximumSizeBytes = 64 * 1024 * 1024;
  PaintingBinding.instance.imageCache.maximumSize = 200;
  MediaKit.ensureInitialized();
  final (_, _, _, _, pb, bs, _) = await (
    AppVersionService.instance.init(),
    AppLogger.instance.init(),
    LocaleService.instance.load(),
    ThemeService.instance.load(),
    PlaybackSettings.load(),
    BrowserSettings.load(),
    SmbStreamProxy.instance.start(),
  ).wait;
  ThumbnailService.instance.syncSettings(pb, bs);
  runApp(const SmbVideoPlayerApp());
}

class SmbVideoPlayerApp extends StatelessWidget {
  const SmbVideoPlayerApp({super.key});

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<Locale?>(
      valueListenable: LocaleService.instance.localeNotifier,
      builder: (context, locale, _) {
        return ValueListenableBuilder<AppThemeState>(
          valueListenable: ThemeService.instance.themeNotifier,
          builder: (context, themeState, _) {
            final svc = ThemeService.instance;
            return MaterialApp(
              title: 'PlayerXReader',
              debugShowCheckedModeBanner: false,
              locale: locale,
              localizationsDelegates: AppLocalizations.localizationsDelegates,
              supportedLocales: AppLocalizations.supportedLocales,
              themeMode: themeState.mode.flutterThemeMode,
              theme: svc.buildLightTheme(themeState.accent),
              darkTheme: svc.buildDarkTheme(
                themeState.accent,
                oled: themeState.isOled,
              ),
              home: const HomeScreen(),
            );
          },
        );
      },
    );
  }
}
