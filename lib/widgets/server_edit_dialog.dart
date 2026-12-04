import 'dart:math';

import 'package:flutter/material.dart';

import '../l10n/l10n_ext.dart';
import '../models/smb_server.dart';

/// 弹出添加或编辑网络存储服务器（SMB 3.0 / WebDAV）的配置对话框。
///
/// 弹窗尺寸保持固定，避免切换协议或 HTTPS 开关时发生界面跳动。
Future<SmbServerConfig?> showServerEditDialog(
  BuildContext context, {
  SmbServerConfig? existing,
}) async {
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

  try {
    return await showDialog<SmbServerConfig>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setModalState) {
          final isWebDav = protocol == ServerProtocol.webdav;
          final screenSize = MediaQuery.of(ctx).size;
          final dialogWidth = min(400.0, screenSize.width - 48.0);
          final dialogHeight = min(500.0, screenSize.height * 0.72);

          return AlertDialog(
            title: Text(existing == null ? '添加网络服务器' : '编辑网络服务器'),
            content: SizedBox(
              width: dialogWidth,
              height: dialogHeight,
              child: SingleChildScrollView(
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
                      decoration: InputDecoration(
                        labelText: context.l10n.serverDisplayNameHint,
                      ),
                    ),
                    TextField(
                      controller: hostCtrl,
                      decoration: InputDecoration(
                        labelText:
                            isWebDav ? '主机 IP / 域名 / URL *' : '主机 IP / 域名 *',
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
                            decoration: InputDecoration(labelText: context.l10n.serverPortLabel),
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
                      decoration: InputDecoration(labelText: context.l10n.serverPassLabel),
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
                        title: Text(context.l10n.serverHttpsLabel),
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
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: Text(context.l10n.cancel),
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
  } finally {
    nameCtrl.dispose();
    hostCtrl.dispose();
    portCtrl.dispose();
    shareCtrl.dispose();
    userCtrl.dispose();
    passCtrl.dispose();
  }
}
