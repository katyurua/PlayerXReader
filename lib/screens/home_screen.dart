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
import '../services/webdav_service.dart';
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
    if (server.isWebDav) {
      WebDavService.instance.registerConfig(server);
      Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) => BrowserScreen(
            title: server.name,
            sourceType: MediaSourceType.webdav,
            initialPath: '',
            smbServer: server,
          ),
        ),
      );
      return;
    }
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
    ServerProtocol protocol = existing?.protocol ?? ServerProtocol.smb;
    final nameCtrl = TextEditingController(text: existing?.name ?? '');
    final hostCtrl = TextEditingController(text: existing?.host ?? '');
    final portCtrl = TextEditingController(
      text: (existing?.port ?? (protocol == ServerProtocol.webdav ? 5005 : 445))
          .toString(),
    );
    final shareCtrl = TextEditingController(text: existing?.share ?? '');
    final userCtrl = TextEditingController(text: existing?.username ?? '');
    final passCtrl = TextEditingController(text: existing?.password ?? '');
    bool requireEncryption = existing?.requireEncryption ?? false;
    bool useHttps = existing?.useHttps ?? false;
    bool allowInsecureCert = existing?.allowInsecureCert ?? true;

    final saved = await showDialog<SmbServerConfig>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setModalState) {
          final isWebDav = protocol == ServerProtocol.webdav;
          return AlertDialog(
            title: Text(existing == null ? '添加网络服务器' : '编辑网络服务器'),
            content: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  SegmentedButton<ServerProtocol>(
                    segments: const [
                      ButtonSegment(
                        value: ServerProtocol.smb,
                        label: Text('SMB 3.0'),
                        icon: Icon(Icons.storage_rounded, size: 16),
                      ),
                      ButtonSegment(
                        value: ServerProtocol.webdav,
                        label: Text('WebDAV'),
                        icon: Icon(Icons.cloud_outlined, size: 16),
                      ),
                    ],
                    selected: {protocol},
                    onSelectionChanged: (sel) {
                      final next = sel.first;
                      setModalState(() {
                        protocol = next;
                        final pText = portCtrl.text.trim();
                        if (next == ServerProtocol.webdav &&
                            (pText == '445' || pText.isEmpty)) {
                          portCtrl.text = useHttps ? '5006' : '5005';
                        } else if (next == ServerProtocol.smb &&
                            (pText == '5005' ||
                                pText == '5006' ||
                                pText == '80' ||
                                pText == '443' ||
                                pText.isEmpty)) {
                          portCtrl.text = '445';
                        }
                      });
                    },
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: nameCtrl,
                    decoration: const InputDecoration(
                      labelText: '显示名称 (例如: 家里NAS)',
                    ),
                  ),
                  TextField(
                    controller: hostCtrl,
                    decoration: InputDecoration(
                      labelText: isWebDav ? '主机 IP / 域名 / URL *' : '主机 IP / 域名 *',
                      hintText: isWebDav
                          ? '192.168.1.10 或 https://nas.example.com:5006/dav'
                          : '192.168.1.10',
                    ),
                  ),
                  Row(
                    children: [
                      Expanded(
                        flex: 2,
                        child: TextField(
                          controller: shareCtrl,
                          decoration: InputDecoration(
                            labelText:
                                isWebDav ? '基础路径 (可选)' : '共享名 (留空自动列出)',
                            hintText: isWebDav ? '/dav' : 'Movies',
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
                    decoration: InputDecoration(
                      labelText: isWebDav ? '用户名 (可选)' : '用户名 (留空则 guest)',
                    ),
                  ),
                  TextField(
                    controller: passCtrl,
                    obscureText: true,
                    decoration: const InputDecoration(labelText: '密码'),
                  ),
                  const SizedBox(height: 8),
                  if (!isWebDav)
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('强制 SMB3 加密 (Seal)'),
                      subtitle: const Text('AES-GCM 传输加密'),
                      value: requireEncryption,
                      onChanged: (v) =>
                          setModalState(() => requireEncryption = v),
                    )
                  else ...[
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('使用 HTTPS'),
                      subtitle: const Text('加密传输 (默认端口 5006 / 443)'),
                      value: useHttps,
                      onChanged: (v) {
                        setModalState(() {
                          useHttps = v;
                          final pText = portCtrl.text.trim();
                          if (v && pText == '5005') portCtrl.text = '5006';
                          if (!v && pText == '5006') portCtrl.text = '5005';
                        });
                      },
                    ),
                    if (useHttps)
                      SwitchListTile(
                        contentPadding: EdgeInsets.zero,
                        title: const Text('允许自签名证书'),
                        subtitle: const Text('局域网 NAS HTTPS 建议开启'),
                        value: allowInsecureCert,
                        onChanged: (v) =>
                            setModalState(() => allowInsecureCert = v),
                      ),
                  ],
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
                  var host = hostCtrl.text.trim();
                  if (host.isEmpty) return;
                  var finalHttps = useHttps;
                  var finalPort = int.tryParse(portCtrl.text.trim()) ??
                      (isWebDav ? (useHttps ? 5006 : 5005) : 445);
                  var finalShare = shareCtrl.text.trim();

                  if (isWebDav &&
                      (host.startsWith('http://') ||
                          host.startsWith('https://'))) {
                    final parsed = Uri.tryParse(host);
                    if (parsed != null && parsed.host.isNotEmpty) {
                      finalHttps = parsed.scheme == 'https';
                      host = parsed.host;
                      if (parsed.hasPort) {
                        finalPort = parsed.port;
                      } else if (portCtrl.text.trim() == '5005' ||
                          portCtrl.text.trim() == '5006') {
                        finalPort = finalHttps ? 443 : 80;
                      }
                      if (finalShare.isEmpty &&
                          parsed.path.isNotEmpty &&
                          parsed.path != '/') {
                        finalShare = parsed.path;
                      }
                    }
                  }

                  final config = SmbServerConfig(
                    id: existing?.id ??
                        DateTime.now().millisecondsSinceEpoch.toString(),
                    name: nameCtrl.text.trim().isEmpty
                        ? host
                        : nameCtrl.text.trim(),
                    protocol: protocol,
                    host: host,
                    port: finalPort,
                    share: finalShare,
                    username: userCtrl.text.trim(),
                    password: passCtrl.text,
                    requireEncryption: requireEncryption,
                    useHttps: finalHttps,
                    allowInsecureCert: allowInsecureCert,
                  );
                  Navigator.pop(ctx, config);
                },
                child: const Text('保存'),
              ),
            ],
          );
        },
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
    WebDavService.instance.disposeServer(saved.id);
    await _saveServers();
  }

  Future<void> _deleteServer(SmbServerConfig server) async {
    setState(() => _servers.removeWhere((s) => s.id == server.id));
    await SmbService.instance.disconnect(server.id);
    WebDavService.instance.disposeServer(server.id);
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
                      '网络存储 (SMB / WebDAV)',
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
                          const Text('还没有保存的网络存储服务器'),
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
                        leading: CircleAvatar(
                          child: Icon(
                            s.isWebDav
                                ? Icons.cloud_outlined
                                : Icons.storage_rounded,
                          ),
                        ),
                        title: Row(
                          children: [
                            Flexible(
                              child: Text(
                                s.name,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                            const SizedBox(width: 8),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 6,
                                vertical: 2,
                              ),
                              decoration: BoxDecoration(
                                color: Theme.of(context)
                                    .colorScheme
                                    .secondaryContainer,
                                borderRadius: BorderRadius.circular(6),
                              ),
                              child: Text(
                                s.isWebDav ? 'WebDAV' : 'SMB',
                                style: const TextStyle(fontSize: 11),
                              ),
                            ),
                          ],
                        ),
                        subtitle: Text(s.displayAddress),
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
