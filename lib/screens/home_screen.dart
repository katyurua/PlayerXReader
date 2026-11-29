import 'dart:io';
import 'package:flutter/material.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';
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
import 'settings_screen.dart';

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  static const _prefsKey = 'saved_smb_servers_v1';
  static const _secureStorage = FlutterSecureStorage();
  List<SmbServerConfig> _servers = [];
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _loadServers();
  }

  Future<void> _loadServers() async {
    String? raw;
    try {
      raw = await _secureStorage.read(key: _prefsKey);
    } catch (_) {}

    // Migrate legacy plaintext SharedPreferences if present, then wipe it.
    if (raw == null || raw.isEmpty) {
      final prefs = await SharedPreferences.getInstance();
      final legacy = prefs.getString(_prefsKey);
      if (legacy != null && legacy.isNotEmpty) {
        raw = legacy;
        try {
          await _secureStorage.write(key: _prefsKey, value: legacy);
          await prefs.remove(_prefsKey);
        } catch (_) {}
      }
    }

    if (raw != null && raw.isNotEmpty) {
      try {
        _servers = SmbServerConfig.decodeList(raw);
      } catch (_) {}
    }
    if (mounted) {
      setState(() => _loading = false);
    }
  }

  Future<void> _saveServers() async {
    await _secureStorage.write(
      key: _prefsKey,
      value: SmbServerConfig.encodeList(_servers),
    );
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
    if (server.share.trim().isEmpty) {
      await _pickShareAndOpen(server);
      return;
    }

    if (!mounted) return;
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => BrowserScreen(
          title: '${server.name} (${server.share})',
          sourceType: MediaSourceType.smb,
          initialPath: '',
          smbServer: server,
        ),
      ),
    );
  }

  Future<void> _pickShareAndOpen(SmbServerConfig server) async {
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (_) => const Center(child: CircularProgressIndicator()),
    );
    try {
      final shares = await SmbService.instance.listShares(server);
      if (!mounted) return;
      Navigator.pop(context);

      if (shares.isEmpty) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('未发现可用的 SMB 共享目录')),
        );
        return;
      }

      final chosen = await showDialog<String>(
        context: context,
        builder: (ctx) => SimpleDialog(
          title: Text('选择共享目录 - ${server.host}'),
          children: shares
              .map(
                (s) => SimpleDialogOption(
                  onPressed: () => Navigator.pop(ctx, s),
                  child: Row(
                    children: [
                      const Icon(Icons.folder_shared_rounded, size: 20),
                      const SizedBox(width: 12),
                      Text(s, style: const TextStyle(fontSize: 16)),
                    ],
                  ),
                ),
              )
              .toList(),
        ),
      );
      if (chosen == null || !mounted) return;
      final scoped = SmbServerConfig(
        id: '${server.id}_$chosen',
        name: server.name,
        host: server.host,
        port: server.port,
        share: chosen,
        username: server.username,
        password: server.password,
        domain: server.domain,
        requireEncryption: server.requireEncryption,
      );
      Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) => BrowserScreen(
            title: '${server.name} ($chosen)',
            sourceType: MediaSourceType.smb,
            initialPath: '',
            smbServer: scoped,
          ),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      Navigator.pop(context);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('连接失败: $e')),
      );
    }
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
                const SizedBox(height: 20),
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Text(
                      'SMB 3.0 网络共享',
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
                          'smb://${s.host}:${s.port}/${s.share.isEmpty ? '(自动选择共享)' : s.share}',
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
              ],
            ),
    );
  }
}
