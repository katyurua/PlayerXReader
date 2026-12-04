import 'package:flutter/material.dart';

import '../../l10n/l10n_ext.dart';
import '../../models/smb_settings.dart';
import '../../services/smb_service.dart';
import '../../services/smb_stream_proxy.dart';

class SmbSettingsScreen extends StatefulWidget {
  const SmbSettingsScreen({super.key});

  @override
  State<SmbSettingsScreen> createState() => _SmbSettingsScreenState();
}

class _SmbSettingsScreenState extends State<SmbSettingsScreen> {
  SmbSettings _settings = const SmbSettings();
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final loaded = await SmbSettings.load();
    if (mounted) {
      setState(() {
        _settings = loaded;
        _loading = false;
      });
    }
  }

  Future<void> _update(SmbSettings next, {bool reconnect = false}) async {
    setState(() => _settings = next);
    await next.save();
    await SmbStreamProxy.instance.reloadSettings();
    if (reconnect) {
      await SmbService.instance.disconnectAll();
    }
  }

  Future<void> _pickInt({
    required String title,
    required List<int> options,
    required int current,
    required String unit,
    required ValueChanged<int> onSelected,
  }) async {
    final chosen = await showModalBottomSheet<int>(
      context: context,
      builder: (ctx) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            Padding(
              padding: const EdgeInsets.all(16),
              child: Text(title, style: Theme.of(context).textTheme.titleMedium),
            ),
            const Divider(height: 1),
            ...options.map(
              (v) => ListTile(
                title: Text('$v $unit'),
                trailing: v == current
                    ? Icon(Icons.check,
                        color: Theme.of(context).colorScheme.primary)
                    : null,
                onTap: () => Navigator.pop(ctx, v),
              ),
            ),
          ],
        ),
      ),
    );
    if (chosen != null) onSelected(chosen);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text(context.l10n.smbSettingsTitle)),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: const EdgeInsets.all(16),
              children: [
                Card(
                  child: Column(
                    children: [
                      ListTile(
                        leading: const Icon(Icons.hub_outlined),
                        title: Text(context.l10n.smbWorkersTitle),
                        subtitle: Text(context.l10n.smbWorkersSub(_settings.workers)),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () => _pickInt(
                          title: context.l10n.smbWorkersTitle,
                          options: const [2, 4, 6, 8],
                          current: _settings.workers,
                          unit: '个',
                          onSelected: (v) => _update(
                            _settings.copyWith(workers: v),
                            reconnect: true,
                          ),
                        ),
                      ),
                      const Divider(height: 1),
                      ListTile(
                        leading: const Icon(Icons.hourglass_bottom_rounded),
                        title: const Text('请求超时时间'),
                        subtitle: Text('${_settings.timeoutSeconds} 秒'),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () => _pickInt(
                          title: '请求超时时间',
                          options: const [10, 20, 30, 60],
                          current: _settings.timeoutSeconds,
                          unit: '秒',
                          onSelected: (v) => _update(
                            _settings.copyWith(timeoutSeconds: v),
                            reconnect: true,
                          ),
                        ),
                      ),
                      const Divider(height: 1),
                      SwitchListTile(
                        secondary: const Icon(Icons.lock_outline_rounded),
                        title: const Text('默认强制 SMB3 加密 (Seal)'),
                        subtitle: const Text('全局启用 AES-GCM 传输加密'),
                        value: _settings.defaultSeal,
                        onChanged: (v) => _update(
                          _settings.copyWith(defaultSeal: v),
                          reconnect: true,
                        ),
                      ),
                      const Divider(height: 1),
                      ListTile(
                        leading: const Icon(Icons.view_module_outlined),
                        title: const Text('代理读取分块大小'),
                        subtitle: Text('${_settings.blockSizeKb} KB'),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () => _pickInt(
                          title: '代理读取分块大小',
                          options: const [64, 128, 256, 512],
                          current: _settings.blockSizeKb,
                          unit: 'KB',
                          onSelected: (v) =>
                              _update(_settings.copyWith(blockSizeKb: v)),
                        ),
                      ),
                      const Divider(height: 1),
                      ListTile(
                        leading: const Icon(Icons.fast_forward_outlined),
                        title: const Text('按需预读块数 (Read-ahead)'),
                        subtitle: Text('${_settings.readAheadBlocks} 块'),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () => _pickInt(
                          title: '按需预读块数',
                          options: const [0, 1, 2, 4],
                          current: _settings.readAheadBlocks,
                          unit: '块',
                          onSelected: (v) =>
                              _update(_settings.copyWith(readAheadBlocks: v)),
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


