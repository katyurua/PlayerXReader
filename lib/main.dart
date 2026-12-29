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
import 'services/video_engine_service.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  String? mediaKitInitError;
  try {
    MediaKit.ensureInitialized();
  } catch (e, st) {
    mediaKitInitError = '$e';
    debugPrint('MediaKit.ensureInitialized failed: $e\n$st');
  }
  final (_, _, _, _, pb, bs, _) = await (
    AppVersionService.instance.init(),
    AppLogger.instance.init(),
    LocaleService.instance.load(),
    ThemeService.instance.load(),
    PlaybackSettings.load(),
    BrowserSettings.load(),
    SmbStreamProxy.instance.start(),
  ).wait;
  if (mediaKitInitError != null) {
    AppLogger.instance.log(
      'ENGINE',
      'MediaKit.ensureInitialized 异常（已拦截避免启动黑屏）: $mediaKitInitError',
    );
  }
  await VideoEngineService.instance.init(playbackSettings: pb);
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