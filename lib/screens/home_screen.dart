import 'dart:io';
import 'package:flutter/material.dart';
import 'package:permission_handler/permission_handler.dart';
import '../services/secure_storage_service.dart';
import '../models/browser_item.dart';
import '../models/comic_settings.dart';
import '../models/gesture_settings.dart';
import '../models/playback_settings.dart';
import '../services/media_history_service.dart';
import '../services/app_logger.dart';
import 'package:flutter/services.dart';
import '../services/app_logger.dart';
import '../services/streaming_zip_reader.dart';
import '../services/thumbnail_service.dart';
import '../models/smb_server.dart';
import '../services/smb_service.dart';
import 'browser_screen.dart';
import 'recent_history_screens.dart';
import 'settings_screen.dart';

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  List<SmbServerConfig> _servers = [];
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _loadServers();
  }

  Future<void> _loadServers() async {
    final loaded = await SecureStorageService.instance.loadSmbServers();
    if (mounted) {
      setState(() {
        _servers = loaded;
        _loading = false;
      });
    }
  }

  Future<void> _saveServers() async {
    await SecureStorageService.instance.saveSmbServers(_servers);
  }

  Future<void> _openLocalBrowser() async {
    if (Platform.isAndroid) {
      var status = await Permission.videos.status;
      if (!status.isGranted) {
        status = await Permission.videos.request();
      }
      if (!status.isGranted) {
        final storage = await Permission.storage.request();
        if (!storage.isGranted && mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('需要存储/视频权限才能浏览本地文件')),
          );
          return;
        }
      }
    }

    if (!mounted) return;
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => const BrowserScreen(
          title: '本地文件',
          sourceType: MediaSourceType.local,
          initialPath: '/storage/emulated/0',
        ),
      ),
    );
  }

  Future<void> _openSmbServer(SmbServerConfig server) async {
    if (!mounted) return;
    final hasShare = server.share.trim().isNotEmpty;
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => BrowserScreen(
          title: hasShare ? '${server.name} (${server.share})' : server.name,
          sourceType: MediaSourceType.smb,
          initialPath: '',
          smbServer: server,
        ),
      ),
    );
  }


  Future<void> _showServerDialog({SmbServerConfig? existing}) async {
    final nameCtrl = TextEditingController(text: existing?.name ?? '');
    final hostCtrl = TextEditingController(text: existing?.host ?? '');
    final portCtrl =
        TextEditingController(text: (existing?.port ?? 445).toString());
    final shareCtrl = TextEditingController(text: existing?.share ?? '');
    final userCtrl = TextEditingController(text: existing?.username ?? '');
    final passCtrl = TextEditingController(text: existing?.password ?? '');
    bool requireEncryption = existing?.requireEncryption ?? false;

    final saved = await showDialog<SmbServerConfig>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setModalState) => AlertDialog(
          title: Text(existing == null ? '添加 SMB3 服务器' : '编辑 SMB 服务器'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextField(
                  controller: nameCtrl,
                  decoration: const InputDecoration(
                    labelText: '显示名称 (例如: 家里NAS)',
                  ),
                ),
                TextField(
                  controller: hostCtrl,
                  decoration: const InputDecoration(
                    labelText: '主机 IP / 域名 *',
                    hintText: '192.168.1.10',
                  ),
                ),
                Row(
                  children: [
                    Expanded(
                      flex: 2,
                      child: TextField(
                        controller: shareCtrl,
                        decoration: const InputDecoration(
                          labelText: '共享名 (留空自动列出)',
                          hintText: 'Movies',
                        ),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: TextField(
                        controller: portCtrl,
                        keyboardType: TextInputType.number,
                        decoration: const InputDecoration(labelText: '端口'),
                      ),
                    ),
                  ],
                ),
                TextField(
                  controller: userCtrl,
                  decoration: const InputDecoration(
                    labelText: '用户名 (留空则 guest)',
                  ),
                ),
                TextField(
                  controller: passCtrl,
                  obscureText: true,
                  decoration: const InputDecoration(labelText: '密码'),
                ),
                const SizedBox(height: 8),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('强制 SMB3 加密 (Seal)'),
                  subtitle: const Text('AES-GCM 传输加密'),
                  value: requireEncryption,
                  onChanged: (v) =>
                      setModalState(() => requireEncryption = v),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () {
                final host = hostCtrl.text.trim();
                if (host.isEmpty) return;
                final config = SmbServerConfig(
                  id: existing?.id ??
                      DateTime.now().millisecondsSinceEpoch.toString(),
                  name: nameCtrl.text.trim().isEmpty
                      ? host
                      : nameCtrl.text.trim(),
                  host: host,
                  port: int.tryParse(portCtrl.text.trim()) ?? 445,
                  share: shareCtrl.text.trim(),
                  username: userCtrl.text.trim(),
                  password: passCtrl.text,
                  requireEncryption: requireEncryption,
                );
                Navigator.pop(ctx, config);
              },
              child: const Text('保存'),
            ),
          ],
        ),
      ),
    );

    if (saved == null) return;
    setState(() {
      final idx = _servers.indexWhere((s) => s.id == saved.id);
      if (idx >= 0) {
        _servers[idx] = saved;
      } else {
        _servers.add(saved);
      }
    });
    await SmbService.instance.disconnect(saved.id);
    await _saveServers();
  }

  Future<void> _deleteServer(SmbServerConfig server) async {
    setState(() => _servers.removeWhere((s) => s.id == server.id));
    await SmbService.instance.disconnect(server.id);
    await _saveServers();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('SMB 视频播放器'),
        actions: [
          IconButton(
            icon: const Icon(Icons.add_rounded),
            tooltip: '添加 SMB 服务器',
            onPressed: () => _showServerDialog(),
          ),
          IconButton(
            icon: const Icon(Icons.settings_rounded),
            tooltip: '手势设置',
            onPressed: () {
              Navigator.push(
                context,
                MaterialPageRoute(builder: (_) => const SettingsScreen()),
              );
            },
          ),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: const EdgeInsets.all(16),
              children: [
                // 1. 网络存储排第一
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Text(
                      '网络存储 (SMB 3.0)',
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                    TextButton.icon(
                      onPressed: () => _showServerDialog(),
                      icon: const Icon(Icons.add, size: 18),
                      label: const Text('添加服务器'),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                if (_servers.isEmpty)
                  Card(
                    child: Padding(
                      padding: const EdgeInsets.all(24),
                      child: Column(
                        children: [
                          Icon(
                            Icons.dns_outlined,
                            size: 48,
                            color: Theme.of(context).colorScheme.outline,
                          ),
                          const SizedBox(height: 12),
                          const Text('还没有保存的 SMB 服务器'),
                          const SizedBox(height: 8),
                          FilledButton.tonal(
                            onPressed: () => _showServerDialog(),
                            child: const Text('立即添加'),
                          ),
                        ],
                      ),
                    ),
                  )
                else
                  ..._servers.map(
                    (s) => Card(
                      margin: const EdgeInsets.only(bottom: 10),
                      child: ListTile(
                        leading: const CircleAvatar(
                          child: Icon(Icons.storage_rounded),
                        ),
                        title: Text(s.name),
                        subtitle: Text(
                          'smb://${s.host}:${s.port}/${s.share.isEmpty ? '' : s.share}',
                        ),
                        onTap: () => _openSmbServer(s),
                        trailing: PopupMenuButton<String>(
                          onSelected: (v) {
                            if (v == 'edit') _showServerDialog(existing: s);
                            if (v == 'delete') _deleteServer(s);
                          },
                          itemBuilder: (_) => const [
                            PopupMenuItem(value: 'edit', child: Text('编辑')),
                            PopupMenuItem(value: 'delete', child: Text('删除')),
                          ],
                        ),
                      ),
                    ),
                  ),
                const SizedBox(height: 16),

                // 2. 其他功能入口放在两者之间：最近访问 & 最近播放
                Text(
                  '快捷记录',
                  style: Theme.of(context).textTheme.titleMedium,
                ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    Expanded(
                      child: Card(
                        child: ListTile(
                          leading: const Icon(Icons.history_rounded,
                              color: Color(0xFFFFC857)),
                          title: const Text('最近访问'),
                          subtitle: const Text('历史目录路径'),
                          onTap: () => Navigator.push(
                            context,
                            MaterialPageRoute(
                              builder: (_) => const RecentVisitsScreen(),
                            ),
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Card(
                        child: ListTile(
                          leading: const Icon(Icons.play_circle_outline_rounded,
                              color: Color(0xFF4F8EF7)),
                          title: const Text('最近播放'),
                          subtitle: const Text('视频播放记录'),
                          onTap: () => Navigator.push(
                            context,
                            MaterialPageRoute(
                              builder: (_) => const RecentPlaybackScreen(),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 16),

                // 3. 本地存储排最后
                Text(
                  '本地存储',
                  style: Theme.of(context).textTheme.titleMedium,
                ),
                const SizedBox(height: 8),
                Card(
                  child: ListTile(
                    leading: const CircleAvatar(
                      child: Icon(Icons.smartphone_rounded),
                    ),
                    title: const Text('本地存储'),
                    subtitle: const Text('/storage/emulated/0'),
                    trailing: const Icon(Icons.chevron_right_rounded),
                    onTap: _openLocalBrowser,
                  ),
                ),
              ],
            ),
    );
  }
}
