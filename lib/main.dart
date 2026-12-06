import 'package:flutter/material.dart';
import 'package:media_kit/media_kit.dart';

import 'l10n/generated/app_localizations.dart';
import 'screens/home_screen.dart';
import 'services/app_logger.dart';
import 'services/app_version_service.dart';
import 'models/browser_settings.dart';
import 'models/playback_settings.dart';
import 'services/locale_service.dart';
import 'services/thumbnail_service.dart';
import 'services/smb_stream_proxy.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await AppVersionService.instance.init();
  MediaKit.ensureInitialized();
  await AppLogger.instance.init();
  await LocaleService.instance.load();
  final pb = await PlaybackSettings.load();
  ThumbnailService.instance.setMaxWorkers(pb.thumbnailConcurrency);
  ThumbnailService.instance.setNativeEngine(pb.thumbNativeEngine);
  final bs = await BrowserSettings.load();
  ThumbnailService.instance.syncExpOptions(bs);
  ThumbnailService.instance.setDebugOverlay(pb.thumbDebugOverlay);
  await SmbStreamProxy.instance.start();
  runApp(const SmbVideoPlayerApp());
}

class SmbVideoPlayerApp extends StatelessWidget {
  const SmbVideoPlayerApp({super.key});

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<Locale?>(
      valueListenable: LocaleService.instance.localeNotifier,
      builder: (context, locale, _) {
        return MaterialApp(
          title: 'PlayerXReader',
          debugShowCheckedModeBanner: false,
          locale: locale,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          theme: ThemeData(
            useMaterial3: true,
            brightness: Brightness.dark,
            colorSchemeSeed: const Color(0xFF4F8EF7),
            scaffoldBackgroundColor: const Color(0xFF0E1015),
            cardColor: const Color(0xFF171A23),
            appBarTheme: const AppBarTheme(
              backgroundColor: Color(0xFF0E1015),
              elevation: 0,
            ),
          ),
          home: const HomeScreen(),
        );
      },
    );
  }
}
