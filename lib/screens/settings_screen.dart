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
import '../services/theme_service.dart';
import '../services/seek_preview_service.dart';
import '../services/smb_service.dart';
import '../services/smb_stream_proxy.dart';
import '../services/streaming_zip_reader.dart';
import '../services/thumbnail_service.dart';
import 'settings/about_screens.dart';
import 'settings/cache_manager_screen.dart';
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

  String _themeModeLabel(BuildContext context, AppThemeMode mode) {
    final l = context.l10n;
    switch (mode) {
      case AppThemeMode.system:
        return l.themeModeSystem;
      case AppThemeMode.light:
        return l.themeModeLight;
      case AppThemeMode.dark:
        return l.themeModeDark;
      case AppThemeMode.oled:
        return l.themeModeOled;
    }
  }

  String _accentLabel(BuildContext context, AppAccentColor accent) {
    final l = context.l10n;
    switch (accent) {
      case AppAccentColor.blue:
        return l.themeColorBlue;
      case AppAccentColor.indigo:
        return l.themeColorIndigo;
      case AppAccentColor.purple:
        return l.themeColorPurple;
      case AppAccentColor.pink:
        return l.themeColorPink;
      case AppAccentColor.rose:
        return l.themeColorRose;
      case AppAccentColor.orange:
        return l.themeColorOrange;
      case AppAccentColor.green:
        return l.themeColorGreen;
      case AppAccentColor.teal:
        return l.themeColorTeal;
    }
  }

  Future<void> _pickTheme(BuildContext context) async {
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (ctx) => SafeArea(
        child: ValueListenableBuilder<AppThemeState>(
          valueListenable: ThemeService.instance.themeNotifier,
          builder: (ctx, state, _) {
            final l = ctx.l10n;
            final scheme = Theme.of(ctx).colorScheme;
            return Padding(
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 20),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    l.themeTitle,
                    style: Theme.of(ctx).textTheme.titleMedium,
                  ),
                  const SizedBox(height: 14),
                  Text(
                    l.themeModeSection,
                    style: Theme.of(ctx).textTheme.labelLarge?.copyWith(
                          color: scheme.onSurfaceVariant,
                        ),
                  ),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: AppThemeMode.values.map((m) {
                      final selected = state.mode == m;
                      final icon = switch (m) {
                        AppThemeMode.system => Icons.brightness_auto_rounded,
                        AppThemeMode.light => Icons.light_mode_rounded,
                        AppThemeMode.dark => Icons.dark_mode_rounded,
                        AppThemeMode.oled => Icons.contrast_rounded,
                      };
                      return ChoiceChip(
                        avatar: Icon(icon, size: 17),
                        label: Text(_themeModeLabel(ctx, m)),
                        selected: selected,
                        onSelected: (_) => ThemeService.instance.setMode(m),
                      );
                    }).toList(),
                  ),
                  const SizedBox(height: 18),
                  Text(
                    l.themeAccentSection,
                    style: Theme.of(ctx).textTheme.labelLarge?.copyWith(
                          color: scheme.onSurfaceVariant,
                        ),
                  ),
                  const SizedBox(height: 10),
                  Wrap(
                    spacing: 12,
                    runSpacing: 12,
                    children: AppAccentColor.values.map((accent) {
                      final selected = state.accent == accent;
                      return InkWell(
                        borderRadius: BorderRadius.circular(12),
                        onTap: () => ThemeService.instance.setAccent(accent),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 4,
                            vertical: 4,
                          ),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Container(
                                width: 38,
                                height: 38,
                                decoration: BoxDecoration(
                                  color: accent.seedColor,
                                  shape: BoxShape.circle,
                                  border: Border.all(
                                    color: selected
                                        ? scheme.onSurface
                                        : Colors.transparent,
                                    width: 2.2,
                                  ),
                                ),
                                child: selected
                                    ? const Icon(
                                        Icons.check_rounded,
                                        color: Colors.white,
                                        size: 20,
                                      )
                                    : null,
                              ),
                              const SizedBox(height: 4),
                              Text(
                                _accentLabel(ctx, accent),
                                style: TextStyle(
                                  fontSize: 11.5,
                                  fontWeight: selected
                                      ? FontWeight.w700
                                      : FontWeight.normal,
                                  color: selected
                                      ? scheme.primary
                                      : scheme.onSurfaceVariant,
                                ),
                              ),
                            ],
                          ),
                        ),
                      );
                    }).toList(),
                  ),
                ],
              ),
            );
          },
        ),
      ),
    );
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
                  title: Text(context.l10n.videoPlaybackSettingsTitle),
                  subtitle: Text(context.l10n.videoPlaybackSettingsSub),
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
                  title: Text(context.l10n.audioSettingsTitle),
                  subtitle: Text(context.l10n.audioSettingsSub),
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
                ValueListenableBuilder<AppThemeState>(
                  valueListenable: ThemeService.instance.themeNotifier,
                  builder: (ctx, themeState, _) => ListTile(
                    leading: const Icon(Icons.palette_outlined),
                    title: Text(context.l10n.themeTitle),
                    subtitle: Text(
                      '${_themeModeLabel(context, themeState.mode)} · ${_accentLabel(context, themeState.accent)}',
                    ),
                    trailing: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Container(
                          width: 14,
                          height: 14,
                          decoration: BoxDecoration(
                            color: themeState.accent.seedColor,
                            shape: BoxShape.circle,
                          ),
                        ),
                        const SizedBox(width: 6),
                        const Icon(Icons.chevron_right),
                      ],
                    ),
                    onTap: () => _pickTheme(context),
                  ),
                ),
                const Divider(height: 1),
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
                  onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const CacheManagerScreen())),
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

