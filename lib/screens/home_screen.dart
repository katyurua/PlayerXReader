import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:permission_handler/permission_handler.dart';

import '../models/browser_item.dart';
import '../models/browser_settings.dart';
import '../l10n/l10n_ext.dart';
import '../models/smb_server.dart';
import '../services/app_database.dart';
import '../services/mini_audio_player_service.dart';
import '../services/music_cache_service.dart';
import '../services/remote_server_repository.dart';
import '../widgets/mini_audio_player_bar.dart';
import '../widgets/server_edit_dialog.dart';
import 'audio_player_screen.dart';
import 'browser_screen.dart';
import 'cached_music_screen.dart';
import 'player_screen.dart';
import 'recent_history_screens.dart';
import 'settings_screen.dart';

part 'home_network_storage_tab.dart';

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  int _tabIndex = 0;
  final List<GlobalKey<NavigatorState>> _tabNavKeys = List.generate(
    4,
    (_) => GlobalKey<NavigatorState>(),
  );

  Widget _buildTabNavigator(int index, Widget root) {
    return Navigator(
      key: _tabNavKeys[index],
      onGenerateRoute: (_) => MaterialPageRoute(builder: (_) => root),
    );
  }

  Future<void> _handleSystemBack() async {
    final nav = _tabNavKeys[_tabIndex].currentState;
    if (nav != null && nav.canPop()) {
      await nav.maybePop();
      return;
    }
    await SystemNavigator.pop();
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) {
          _handleSystemBack();
        }
      },
      child: Scaffold(
        body: Column(
          children: [
            Expanded(
              child: IndexedStack(
                index: _tabIndex,
                children: [
                  _buildTabNavigator(0, const _NetworkStorageTab()),
                  _buildTabNavigator(1, const _LocalStorageTab()),
                  _buildTabNavigator(2, const _HistoryTab()),
                  _buildTabNavigator(3, const SettingsScreen(embedded: true)),
                ],
              ),
            ),
            MiniAudioPlayerBar(
              useBottomSafeArea: false,
              onExpand: () {
                final resume = MiniAudioPlayerService.instance.detachForResume();
                if (resume == null) return;
                Navigator.of(context, rootNavigator: true).push(
                  PageRouteBuilder<bool>(
                    transitionDuration: const Duration(milliseconds: 160),
                    reverseTransitionDuration: const Duration(milliseconds: 140),
                    pageBuilder: (_, __, ___) => AudioPlayerScreen(
                      playlist: resume.playlist,
                      initialIndex: resume.currentIndex,
                      directoryItems: resume.directoryItems,
                      resumeAudio: resume,
                    ),
                    transitionsBuilder: (_, animation, __, child) {
                      final curved = CurvedAnimation(
                        parent: animation,
                        curve: Curves.easeInOutCubic,
                        reverseCurve: Curves.easeInOutCubic,
                      );
                      return SlideTransition(
                        position: Tween<Offset>(
                          begin: const Offset(0.0, 1.0),
                          end: Offset.zero,
                        ).animate(curved),
                        child: FadeTransition(
                          opacity: Tween<double>(begin: 0.92, end: 1.0).animate(curved),
                          child: child,
                        ),
                      );
                    },
                  ),
                );
              },
            ),
          ],
        ),
        bottomNavigationBar: NavigationBar(
          height: 56,
          labelBehavior: NavigationDestinationLabelBehavior.alwaysHide,
          selectedIndex: _tabIndex,
          onDestinationSelected: (idx) {
            if (idx == _tabIndex) {
              _tabNavKeys[idx].currentState?.popUntil((r) => r.isFirst);
            } else {
              setState(() => _tabIndex = idx);
            }
          },
          destinations: [
            NavigationDestination(
              icon: Icon(Icons.dns_outlined, size: 28),
              selectedIcon: Icon(Icons.dns_rounded, size: 28),
              label: context.l10n.navNetwork,
              tooltip: context.l10n.navNetwork,
            ),
            NavigationDestination(
              icon: Icon(Icons.smartphone_outlined, size: 28),
              selectedIcon: Icon(Icons.smartphone_rounded, size: 28),
              label: context.l10n.navLocal,
              tooltip: context.l10n.navLocal,
            ),
            NavigationDestination(
              icon: Icon(Icons.history_outlined, size: 28),
              selectedIcon: Icon(Icons.history_rounded, size: 28),
              label: context.l10n.navHistory,
              tooltip: context.l10n.navHistory,
            ),
            NavigationDestination(
              icon: Icon(Icons.settings_outlined, size: 28),
              selectedIcon: Icon(Icons.settings_rounded, size: 28),
              label: context.l10n.navSettings,
              tooltip: context.l10n.navSettings,
            ),
          ],
        ),
      ),
    );
  }
}


class _LocalStorageTab extends StatelessWidget {
  const _LocalStorageTab();

  Future<void> _openLocalBrowser(BuildContext context) async {
    if (Platform.isAndroid) {
      var status = await Permission.videos.status;
      if (!status.isGranted) {
        status = await Permission.videos.request();
      }
      if (!status.isGranted) {
        final storage = await Permission.storage.request();
        if (!storage.isGranted && context.mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(context.l10n.localPermissionBanner)),
          );
          return;
        }
      }
    }

    if (!context.mounted) return;
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => BrowserScreen(
          title: context.l10n.localFilesTitle,
          sourceType: MediaSourceType.local,
          initialPath: '/storage/emulated/0',
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text(context.l10n.localStorageTitle)),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Card(
            child: ListTile(
              leading: const CircleAvatar(
                child: Icon(Icons.folder_open_rounded),
              ),
              title: Text(context.l10n.localStorageSub),
              subtitle: const Text('/storage/emulated/0'),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => _openLocalBrowser(context),
            ),
          ),
          const SizedBox(height: 12),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4),
            child: Text(
              context.l10n.localStorageDesc,
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ),
        ],
      ),
    );
  }
}

class _HistoryTab extends StatefulWidget {
  const _HistoryTab();

  @override
  State<_HistoryTab> createState() => _HistoryTabState();
}

class _HistoryTabState extends State<_HistoryTab> {
  bool _expCachedMusicEnabled = false;
  int _cachedMusicBytes = 0;

  @override
  void initState() {
    super.initState();
    MusicCacheService.instance.cacheVersion.addListener(_refreshCacheMeta);
    _refreshCacheMeta();
  }

  @override
  void dispose() {
    MusicCacheService.instance.cacheVersion.removeListener(_refreshCacheMeta);
    super.dispose();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _refreshCacheMeta();
  }

  Future<void> _refreshCacheMeta() async {
    final s = await BrowserSettings.load();
    int bytes = 0;
    if (s.expCachedMusicEnabled) {
      bytes = await MusicCacheService.instance.getTotalCacheBytes();
    }
    if (!mounted) return;
    setState(() {
      _expCachedMusicEnabled = s.expCachedMusicEnabled;
      _cachedMusicBytes = bytes;
    });
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text(context.l10n.navHistory)),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Card(
            margin: const EdgeInsets.only(bottom: 10),
            child: ListTile(
              leading: CircleAvatar(
                child: Icon(
                  Icons.history_rounded,
                  color: Theme.of(context).brightness == Brightness.dark
                      ? const Color(0xFFFFC857)
                      : const Color(0xFFD99400),
                ),
              ),
              title: Text(context.l10n.recentVisits),
              subtitle: Text(context.l10n.recentVisitsSub),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => Navigator.push(
                context,
                MaterialPageRoute(builder: (_) => const RecentVisitsScreen()),
              ),
            ),
          ),
          Card(
            margin: EdgeInsets.only(bottom: _expCachedMusicEnabled ? 10 : 0),
            child: ListTile(
              leading: CircleAvatar(
                child: Icon(
                  Icons.play_circle_outline_rounded,
                  color: Theme.of(context).colorScheme.primary,
                ),
              ),
              title: Text(context.l10n.recentPlays),
              subtitle: Text(context.l10n.recentPlaysSub),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => Navigator.push(
                context,
                MaterialPageRoute(builder: (_) => const RecentPlaybackScreen()),
              ),
            ),
          ),
          if (_expCachedMusicEnabled)
            ValueListenableBuilder<MusicCacheTaskState>(
              valueListenable: MusicCacheService.instance.taskState,
              builder: (_, task, __) {
                final sizeStr = MusicCacheService.formatBytes(_cachedMusicBytes);
                final subText = task.running
                    ? '${task.phase} (${task.completed}/${task.total})'
                    : '${context.l10n.cachedMusicEntrySub} · $sizeStr';
                return Card(
                  child: ListTile(
                    leading: CircleAvatar(
                      child: task.running
                          ? const SizedBox(
                              width: 18,
                              height: 18,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(
                              Icons.library_music_rounded,
                              color: Colors.amber,
                            ),
                    ),
                    title: Text(context.l10n.cachedMusicTitle),
                    subtitle: Text(
                      subText,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () async {
                      await Navigator.push(
                        context,
                        MaterialPageRoute(
                          builder: (_) => const CachedMusicScreen(),
                        ),
                      );
                      _refreshCacheMeta();
                    },
                  ),
                );
              },
            ),
        ],
      ),
    );
  }
}
