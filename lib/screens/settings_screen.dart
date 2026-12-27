import 'package:flutter/material.dart';
import '../services/app_version_service.dart';

import '../l10n/l10n_ext.dart';
import '../models/browser_settings.dart';
import '../models/comic_settings.dart';
import '../models/gesture_settings.dart';
import '../models/playback_settings.dart';
import '../models/smb_settings.dart';
import '../services/app_database.dart';
import '../services/locale_service.dart';
import '../services/seek_preview_service.dart';
import '../services/smb_service.dart';
import '../services/smb_stream_proxy.dart';
import '../services/streaming_zip_reader.dart';
import '../services/thumbnail_service.dart';
import 'settings/about_screens.dart';
import 'settings/browser_settings_screen.dart';
import 'settings/comic_settings_screen.dart';
import 'settings/gesture_settings_screen.dart';
import 'settings/log_settings_screen.dart';
import 'settings/audio_settings_screen.dart';
import 'settings/playback_settings_screen.dart';
import 'settings/experimental_settings_screen.dart';
import 'settings/smb_settings_screen.dart';

class SettingsScreen extends StatelessWidget {
  final bool embedded;

  const SettingsScreen({super.key, this.embedded = false});

  String _fmtBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }

  Future<void> _showClearCacheDialog(BuildContext context) async {
    final thumbBytes = await ThumbnailService.instance.getThumbnailCacheBytes();
    final videoBytes = SmbStreamProxy.instance.estimatedCacheBytes;
    final comicBytes = await StreamingZipReader.getDiskCacheBytes();
    final previewBytes = await SeekPreviewService.getDiskCacheBytes();
    if (!context.mounted) return;

    bool clearThumbs = true;
    bool clearVideo = true;
    bool clearComic = true;
    bool clearPreview = true;

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setModalState) => AlertDialog(
          title: Text(context.l10n.clearCacheTitle),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(context.l10n.thumbCache),
                subtitle: Text(_fmtBytes(thumbBytes)),
                value: clearThumbs,
                onChanged: (v) => setModalState(() => clearThumbs = v ?? false),
              ),
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(context.l10n.videoCache),
                subtitle: Text(_fmtBytes(videoBytes)),
                value: clearVideo,
                onChanged: (v) => setModalState(() => clearVideo = v ?? false),
              ),
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(context.l10n.comicDiskCache),
                subtitle: Text(_fmtBytes(comicBytes)),
                value: clearComic,
                onChanged: (v) => setModalState(() => clearComic = v ?? false),
              ),
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(context.l10n.previewDiskCache),
                subtitle: Text(_fmtBytes(previewBytes)),
                value: clearPreview,
                onChanged: (v) => setModalState(() => clearPreview = v ?? false),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: Text(context.l10n.cancel),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: Text(context.l10n.clear),
            ),
          ],
        ),
      ),
    );

    if (confirmed != true) return;
    if (clearThumbs) {
      await ThumbnailService.instance.clearThumbnailCache();
    }
    if (clearVideo) {
      SmbStreamProxy.instance.clearVideoCache();
    }
    if (clearComic) {
      await StreamingZipReader.clearDiskCache();
    }
    if (clearPreview) {
      await SeekPreviewService.clearDiskCache();
    }
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(context.l10n.clearedSelectedCache)),
      );
    }
  }

  String _langLabel(BuildContext context, AppLanguageMode mode) {
    final l = context.l10n;
    switch (mode) {
      case AppLanguageMode.system:
        return l.languageSystem;
      case AppLanguageMode.zh:
        return l.languageZh;
      case AppLanguageMode.en:
        return l.languageEn;
    }
  }

  Future<void> _pickLanguage(BuildContext context) async {
    final current = LocaleService.instance.mode;
    final chosen = await showModalBottomSheet<AppLanguageMode>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: const EdgeInsets.all(16),
              child: Text(
                context.l10n.languageTitle,
                style: Theme.of(context).textTheme.titleMedium,
              ),
            ),
            const Divider(height: 1),
            ...AppLanguageMode.values.map(
              (m) => ListTile(
                title: Text(_langLabel(context, m)),
                trailing: m == current
                    ? Icon(Icons.check,
                        color: Theme.of(context).colorScheme.primary)
                    : null,
                onTap: () => Navigator.pop(ctx, m),
              ),
            ),
          ],
        ),
      ),
    );
    if (chosen != null) {
      await LocaleService.instance.setMode(chosen);
    }
  }

  Future<void> _confirmClearAllHistory(BuildContext context) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(context.l10n.clearAllHistoryTitle),
        content: Text(context.l10n.clearAllHistoryConfirm),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(context.l10n.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(context.l10n.confirmClear),
          ),
        ],
      ),
    );
    if (ok != true) return;
    await AppDatabase.instance.clearAllHistory();
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(context.l10n.clearAllHistoryDone)),
      );
    }
  }

  Future<void> _resetAllDefaults(BuildContext context) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(context.l10n.resetDefaultsTitle),
        content: Text(context.l10n.resetDefaultsConfirm),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(context.l10n.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(context.l10n.confirm),
          ),
        ],
      ),
    );
    if (ok != true) return;
    await const GestureSettings().save();
    await const PlaybackSettings().save();
    await const SmbSettings().save();
    await const ComicSettings().save();
    await const BrowserSettings().save();
    await SmbStreamProxy.instance.reloadSettings();
    await SmbService.instance.disconnectAll();
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(context.l10n.resetDefaultsDone)),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(context.l10n.settingsTitle),
        automaticallyImplyLeading: !embedded,
      ),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Card(
            child: Column(
              children: [
                ListTile(
                  leading: const Icon(Icons.touch_app_rounded),
                  title: Text(context.l10n.gestureSettingsTitle),
                  subtitle: Text(context.l10n.gestureSettingsSub),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => Navigator.push(
                    context,
                    MaterialPageRoute(
                      builder: (_) => const GestureSettingsScreen(),
                    ),
                  ),
                ),
                const Divider(height: 1),
                ListTile(
                  leading: const Icon(Icons.movie_outlined),
                  title: const Text('视频播放设置'),
                  subtitle: const Text('缓冲、缩略图、进度条预览、音轨/字幕语言、视频后台播放'),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => Navigator.push(
                    context,
                    MaterialPageRoute(
                      builder: (_) => const PlaybackSettingsScreen(),
                    ),
                  ),
                ),
                const Divider(height: 1),
                ListTile(
                  leading: const Icon(Icons.music_note_rounded),
                  title: const Text('音频设置'),
                  subtitle: const Text('音频后台播放、响度标准化、默认歌词排版'),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => Navigator.push(
                    context,
                    MaterialPageRoute(
                      builder: (_) => const AudioSettingsScreen(),
                    ),
                  ),
                ),
                const Divider(height: 1),
                ListTile(
                  leading: const Icon(Icons.view_agenda_outlined),
                  title: Text(context.l10n.browserSettingsTitle),
                  subtitle: Text(context.l10n.browserSettingsSub),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => Navigator.push(
                    context,
                    MaterialPageRoute(
                      builder: (_) => const BrowserSettingsScreen(),
                    ),
                  ),
                ),
                const Divider(height: 1),
                ListTile(
                  leading: const Icon(Icons.menu_book_rounded),
                  title: Text(context.l10n.comicSettingsTitle),
                  subtitle: Text(context.l10n.comicSettingsSub),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => Navigator.push(
                    context,
                    MaterialPageRoute(
                      builder: (_) => const ComicSettingsScreen(),
                    ),
                  ),
                ),
                const Divider(height: 1),
                ListTile(
                  leading: const Icon(Icons.lan_outlined),
                  title: Text(context.l10n.smbSettingsTitle),
                  subtitle: Text(context.l10n.smbSettingsSub),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => Navigator.push(
                    context,
                    MaterialPageRoute(
                      builder: (_) => const SmbSettingsScreen(),
                    ),
                  ),
                ),
                const Divider(height: 1),
                ListTile(
                  leading: const Icon(Icons.science_rounded, color: Colors.amber),
                  title: Row(
                    children: [
                      Expanded(child: Text(context.l10n.experimentalMenuTitle)),
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                        decoration: BoxDecoration(
                          color: Colors.amber,
                          borderRadius: BorderRadius.circular(4),
                        ),
                        child: Text(
                          context.l10n.experimentalBadge,
                          style: const TextStyle(
                            color: Colors.black,
                            fontSize: 10,
                            fontWeight: FontWeight.w800,
                          ),
                        ),
                      ),
                    ],
                  ),
                  subtitle: Text(context.l10n.experimentalMenuSub),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => Navigator.push(
                    context,
                    MaterialPageRoute(
                      builder: (_) => const ExperimentalSettingsScreen(),
                    ),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 16),
          Card(
            child: Column(
              children: [
                ValueListenableBuilder<Locale?>(
                  valueListenable: LocaleService.instance.localeNotifier,
                  builder: (ctx, _, __) => ListTile(
                    leading: const Icon(Icons.language_rounded),
                    title: Text(context.l10n.languageTitle),
                    subtitle: Text(_langLabel(context, LocaleService.instance.mode)),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () => _pickLanguage(context),
                  ),
                ),
                const Divider(height: 1),
                ListTile(
                  leading: const Icon(Icons.bug_report_outlined),
                  title: Text(context.l10n.logSettingsTitle),
                  subtitle: Text(context.l10n.logSettingsSub),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => Navigator.push(
                    context,
                    MaterialPageRoute(builder: (_) => const LogSettingsScreen()),
                  ),
                ),
                const Divider(height: 1),
                ListTile(
                  leading: const Icon(Icons.cleaning_services_outlined),
                  title: Text(context.l10n.clearCacheTitle),
                  subtitle: Text(context.l10n.clearCacheSub),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => _showClearCacheDialog(context),
                ),
                const Divider(height: 1),
                ListTile(
                  leading: const Icon(Icons.history_toggle_off_rounded),
                  title: Text(context.l10n.clearAllHistoryTitle),
                  subtitle: Text(context.l10n.clearAllHistorySub),
                  onTap: () => _confirmClearAllHistory(context),
                ),
                const Divider(height: 1),
                ListTile(
                  leading: const Icon(Icons.restore_rounded),
                  title: Text(context.l10n.resetDefaultsTitle),
                  subtitle: Text(context.l10n.resetDefaultsSub),
                  onTap: () => _resetAllDefaults(context),
                ),
              ],
            ),
          ),
          const SizedBox(height: 16),
          Card(
            child: Column(
              children: [
                ListTile(
                  leading: const Icon(Icons.info_outline_rounded),
                  title: Text(context.l10n.aboutTitle),
                  subtitle: Text('PlayerXReader v${AppVersionService.instance.version}'),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => Navigator.push(
                    context,
                    MaterialPageRoute(builder: (_) => const AboutScreen()),
                  ),
                ),
                const Divider(height: 1),
                ListTile(
                  leading: const Icon(Icons.description_outlined),
                  title: Text(context.l10n.licensesTitle),
                  subtitle: Text(context.l10n.licensesSub),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => Navigator.push(
                    context,
                    MaterialPageRoute(builder: (_) => const LicensesScreen()),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

