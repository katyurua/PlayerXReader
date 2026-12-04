import 'package:flutter/material.dart';

import '../models/browser_settings.dart';
import '../models/comic_settings.dart';
import '../models/gesture_settings.dart';
import '../models/playback_settings.dart';
import '../models/smb_settings.dart';
import '../services/app_database.dart';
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
import 'settings/playback_settings_screen.dart';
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
          title: const Text('清除缓存'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('缩略图缓存'),
                subtitle: Text(_fmtBytes(thumbBytes)),
                value: clearThumbs,
                onChanged: (v) => setModalState(() => clearThumbs = v ?? false),
              ),
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('视频缓存'),
                subtitle: Text(_fmtBytes(videoBytes)),
                value: clearVideo,
                onChanged: (v) => setModalState(() => clearVideo = v ?? false),
              ),
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('漫画磁盘缓存'),
                subtitle: Text(_fmtBytes(comicBytes)),
                value: clearComic,
                onChanged: (v) => setModalState(() => clearComic = v ?? false),
              ),
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('进度条预览磁盘缓存'),
                subtitle: Text(_fmtBytes(previewBytes)),
                value: clearPreview,
                onChanged: (v) => setModalState(() => clearPreview = v ?? false),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('清除'),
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
        const SnackBar(content: Text('已清除所选缓存')),
      );
    }
  }

  Future<void> _confirmClearAllHistory(BuildContext context) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('清空所有浏览记录'),
        content: const Text(
          '确定要清空所有视频播放进度、漫画阅读页数记录与最近访问历史吗？\n（不会删除任何本地或网络文件）',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('确认清空'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    await AppDatabase.instance.clearAllHistory();
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('已清空所有浏览记录')),
      );
    }
  }

  Future<void> _resetAllDefaults(BuildContext context) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('恢复默认设置'),
        content: const Text('将恢复手势设置、播放网络设置与 SMB 参数为默认值，已保存的 SMB 服务器不受影响。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('确认恢复'),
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
        const SnackBar(content: Text('已恢复全部默认设置')),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('设置'),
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
                  title: const Text('手势设置'),
                  subtitle: const Text('自定义单击、双击、长按与滑动手势'),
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
                  leading: const Icon(Icons.play_circle_outline_rounded),
                  title: const Text('播放设置'),
                  subtitle: const Text('网络缓冲、缓存大小与退出缓冲控制'),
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
                  leading: const Icon(Icons.view_agenda_outlined),
                  title: const Text('列表与界面设置'),
                  subtitle: const Text('列表缩略图大小与行间距调节'),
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
                  title: const Text('漫画设置'),
                  subtitle: const Text('缩放算法、条漫分隔线与幻灯片间隔'),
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
                  title: const Text('SMB 网络设置'),
                  subtitle: const Text('并发连接数、超时、预读块与加密参数'),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => Navigator.push(
                    context,
                    MaterialPageRoute(
                      builder: (_) => const SmbSettingsScreen(),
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
                ListTile(
                  leading: const Icon(Icons.bug_report_outlined),
                  title: const Text('调试日志'),
                  subtitle: const Text('开启日志记录、实时查看与导出 .txt'),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => Navigator.push(
                    context,
                    MaterialPageRoute(builder: (_) => const LogSettingsScreen()),
                  ),
                ),
                const Divider(height: 1),
                ListTile(
                  leading: const Icon(Icons.cleaning_services_outlined),
                  title: const Text('清除缓存'),
                  subtitle: const Text('选择清除缩略图或视频缓存'),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => _showClearCacheDialog(context),
                ),
                const Divider(height: 1),
                ListTile(
                  leading: const Icon(Icons.history_toggle_off_rounded),
                  title: const Text('清空所有浏览记录'),
                  subtitle: const Text('清空视频播放进度、漫画页码与最近访问历史'),
                  onTap: () => _confirmClearAllHistory(context),
                ),
                const Divider(height: 1),
                ListTile(
                  leading: const Icon(Icons.restore_rounded),
                  title: const Text('一键恢复默认设置'),
                  subtitle: const Text('重置手势、播放与 SMB 参数'),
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
                  title: const Text('关于'),
                  subtitle: const Text('PlayerXReader v1.0.2'),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => Navigator.push(
                    context,
                    MaterialPageRoute(builder: (_) => const AboutScreen()),
                  ),
                ),
                const Divider(height: 1),
                ListTile(
                  leading: const Icon(Icons.description_outlined),
                  title: const Text('开源许可'),
                  subtitle: const Text('查看核心组件与全部三方库许可协议'),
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

