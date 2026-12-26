import 'package:flutter/material.dart';

import '../../l10n/l10n_ext.dart';
import '../../models/smb_settings.dart';
import '../../services/smb_service.dart';
import '../../services/smb2_avio_service.dart';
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
                        leading: const Icon(Icons.hourglass_bottom_rounded),
                        title: Text(context.l10n.smbTimeoutTitle2),
                        subtitle: Text(context.l10n.smbTimeoutSub(_settings.timeoutSeconds)),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () => _pickInt(
                          title: context.l10n.smbTimeoutTitle2,
                          options: const [10, 20, 30, 60],
                          current: _settings.timeoutSeconds,
                          unit: context.l10n.unitSecSuffix,
                          onSelected: (v) => _update(
                            _settings.copyWith(timeoutSeconds: v),
                            reconnect: true,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(4, 22, 4, 8),
                  child: Text(
                    context.l10n.smbAvioTitle,
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(4, 0, 4, 8),
                  child: Text(
                    context.l10n.smbAvioSub,
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ),
                Card(
                  child: Column(
                    children: [
                      ListTile(
                        leading: const Icon(Icons.memory_rounded),
                        title: Text(context.l10n.smbAvioBlockTitle),
                        subtitle: Text('${_settings.avioBlockKb} KB'),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () => _pickInt(
                          title: context.l10n.smbAvioBlockTitle,
                          options: const [256, 512, 1024],
                          current: _settings.avioBlockKb,
                          unit: 'KB',
                          onSelected: (v) => _update(_settings.copyWith(avioBlockKb: v)),
                        ),
                      ),
                      const Divider(height: 1),
                      ListTile(
                        leading: const Icon(Icons.view_stream_rounded),
                        title: Text(context.l10n.smbAvioBufferTitle),
                        subtitle: Text('${_settings.avioBufferKb} KB'),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () => _pickInt(
                          title: context.l10n.smbAvioBufferTitle,
                          options: const [64, 128, 256],
                          current: _settings.avioBufferKb,
                          unit: 'KB',
                          onSelected: (v) => _update(_settings.copyWith(avioBufferKb: v)),
                        ),
                      ),
                      const Divider(height: 1),
                      ListTile(
                        leading: const Icon(Icons.timelapse_rounded),
                        title: Text(context.l10n.smbAvioBucketTitle),
                        subtitle: Text('${_settings.avioBucketMs} ms'),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () => _pickInt(
                          title: context.l10n.smbAvioBucketTitle,
                          options: const [500, 1000, 2000],
                          current: _settings.avioBucketMs,
                          unit: 'ms',
                          onSelected: (v) => _update(_settings.copyWith(avioBucketMs: v)),
                        ),
                      ),
                      const Divider(height: 1),
                      ListTile(
                        leading: const Icon(Icons.sd_storage_outlined),
                        title: Text(context.l10n.smbAvioDiskCacheTitle),
                        subtitle: Text('${_settings.avioDiskCacheMb} MB'),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () => _pickInt(
                          title: context.l10n.smbAvioDiskCacheTitle,
                          options: const [64, 128, 256, 512, 1024],
                          current: _settings.avioDiskCacheMb,
                          unit: 'MB',
                          onSelected: (v) => _update(_settings.copyWith(avioDiskCacheMb: v)),
                        ),
                      ),
                      const Divider(height: 1),
                      ListTile(
                        leading: const Icon(Icons.cleaning_services_outlined),
                        title: Text(context.l10n.smbAvioClearCacheTitle),
                        subtitle: Text(context.l10n.smbAvioClearCacheSub),
                        onTap: () async {
                          await Smb2AvioService.instance.clearDiskCache();
                          if (mounted) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(content: Text(context.l10n.smbAvioCacheCleared)),
                            );
                          }
                        },
                      ),
                    ],
                  ),
                ),
              ],
            ),
    );
  }
}


