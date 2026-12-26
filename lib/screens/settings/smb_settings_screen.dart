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
                        leading: const Icon(Icons.hub_outlined),
                        title: Text(context.l10n.smbWorkersTitle),
                        subtitle: Text(context.l10n.smbWorkersSub(_settings.workers)),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () => _pickInt(
                          title: context.l10n.smbWorkersTitle,
                          options: const [2, 4, 6, 8],
                          current: _settings.workers,
                          unit: context.l10n.unitCountSuffix,
                          onSelected: (v) => _update(
                            _settings.copyWith(workers: v),
                            reconnect: true,
                          ),
                        ),
                      ),
                      const Divider(height: 1),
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
                      const Divider(height: 1),
                      SwitchListTile(
                        secondary: const Icon(Icons.lock_outline_rounded),
                        title: Text(context.l10n.smbSealTitle),
                        subtitle: Text(context.l10n.smbSealSub),
                        value: _settings.defaultSeal,
                        onChanged: (v) => _update(
                          _settings.copyWith(defaultSeal: v),
                          reconnect: true,
                        ),
                      ),
                      const Divider(height: 1),
                      ListTile(
                        leading: const Icon(Icons.view_module_outlined),
                        title: Text(context.l10n.smbChunkTitle),
                        subtitle: Text(context.l10n.smbChunkSub(_settings.blockSizeKb)),
                        isThreeLine: true,
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () => _pickInt(
                          title: context.l10n.smbChunkTitle,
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
                        title: Text(context.l10n.smbReadAheadBlocksTitle),
                        subtitle: Text(context.l10n.smbReadAheadBlocksSub(_settings.readAheadBlocks)),
                        isThreeLine: true,
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () => _pickInt(
                          title: context.l10n.smbReadAheadDialogTitle,
                          options: const [0, 1, 2, 4],
                          current: _settings.readAheadBlocks,
                          unit: context.l10n.unitBlockSuffix,
                          onSelected: (v) =>
                              _update(_settings.copyWith(readAheadBlocks: v)),
                        ),
                      ),
                    ],
                  ),
                ),
                Container(
                  margin: const EdgeInsets.only(top: 16, bottom: 8),
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                  decoration: BoxDecoration(
                    color: Colors.amber.withValues(alpha: 0.14),
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: Colors.amber.withValues(alpha: 0.45)),
                  ),
                  child: Row(
                    children: [
                      const Icon(Icons.science_rounded, size: 18, color: Colors.amber),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          context.l10n.experimentalSectionTitle,
                          style: const TextStyle(
                            color: Colors.amber,
                            fontWeight: FontWeight.w700,
                            fontSize: 13,
                          ),
                        ),
                      ),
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
                ),
                Card(
                  child: Column(
                    children: [
                      SwitchListTile(
                        secondary: const Icon(Icons.science_rounded, color: Colors.amber),
                        title: Text(context.l10n.expLibsmb2AvioTitle),
                        subtitle: Text(context.l10n.expLibsmb2AvioSub),
                        value: _settings.expLibsmb2AvioEnabled,
                        onChanged: (v) => _update(_settings.copyWith(expLibsmb2AvioEnabled: v)),
                      ),
                      if (_settings.expLibsmb2AvioEnabled) ...[
                        const Divider(height: 1),
                        ListTile(
                          leading: const Icon(Icons.view_stream_rounded, color: Colors.amber),
                          title: Text(context.l10n.expLibsmb2AvioBlockTitle),
                          subtitle: Text('${_settings.expLibsmb2AvioBlockKb} KB'),
                          trailing: const Icon(Icons.chevron_right),
                          onTap: () => _pickInt(
                            title: context.l10n.expLibsmb2AvioBlockTitle,
                            options: const [256, 512, 1024],
                            current: _settings.expLibsmb2AvioBlockKb,
                            unit: 'KB',
                            onSelected: (v) =>
                                _update(_settings.copyWith(expLibsmb2AvioBlockKb: v)),
                          ),
                        ),
                        const Divider(height: 1),
                        ListTile(
                          leading: const Icon(Icons.memory_rounded, color: Colors.amber),
                          title: Text(context.l10n.expLibsmb2AvioBufferTitle),
                          subtitle: Text('${_settings.expLibsmb2AvioBufferKb} KB'),
                          trailing: const Icon(Icons.chevron_right),
                          onTap: () => _pickInt(
                            title: context.l10n.expLibsmb2AvioBufferTitle,
                            options: const [64, 128, 256],
                            current: _settings.expLibsmb2AvioBufferKb,
                            unit: 'KB',
                            onSelected: (v) =>
                                _update(_settings.copyWith(expLibsmb2AvioBufferKb: v)),
                          ),
                        ),
                        const Divider(height: 1),
                        ListTile(
                          leading: const Icon(Icons.timelapse_rounded, color: Colors.amber),
                          title: Text(context.l10n.expLibsmb2AvioBucketTitle),
                          subtitle: Text('${_settings.expLibsmb2AvioBucketMs} ms'),
                          trailing: const Icon(Icons.chevron_right),
                          onTap: () => _pickInt(
                            title: context.l10n.expLibsmb2AvioBucketTitle,
                            options: const [500, 1000, 2000],
                            current: _settings.expLibsmb2AvioBucketMs,
                            unit: 'ms',
                            onSelected: (v) =>
                                _update(_settings.copyWith(expLibsmb2AvioBucketMs: v)),
                          ),
                        ),
                        const Divider(height: 1),
                        ListTile(
                          leading: const Icon(Icons.cleaning_services_outlined, color: Colors.amber),
                          title: Text(context.l10n.expLibsmb2AvioClearCacheTitle),
                          subtitle: Text(context.l10n.expLibsmb2AvioClearCacheSub),
                          onTap: () async {
                            await Smb2AvioService.instance.clearDiskCache();
                            if (mounted) {
                              ScaffoldMessenger.of(context).showSnackBar(
                                SnackBar(content: Text(context.l10n.expLibsmb2AvioCacheCleared)),
                              );
                            }
                          },
                        ),
                      ],
                      const Divider(height: 1),
                      SwitchListTile(
                        secondary: const Icon(Icons.bolt_rounded, color: Colors.amber),
                        title: Text(context.l10n.expProxyOptTitle),
                        subtitle: Text(context.l10n.expProxyOptSub),
                        value: _settings.expProxyOptEnabled,
                        onChanged: (v) => _update(_settings.copyWith(expProxyOptEnabled: v)),
                      ),
                      if (_settings.expProxyOptEnabled) ...[
                        const Divider(height: 1),
                        ListTile(
                          title: Text(context.l10n.expProxyModeTitle),
                          subtitle: Text(
                            _settings.expProxyMode == ExpProxyMode.nativeProxy
                                ? context.l10n.expProxyModeThroughput
                                : context.l10n.expProxyModeLowLatency,
                          ),
                          trailing: const Icon(Icons.chevron_right),
                          onTap: () async {
                            final chosen = await showModalBottomSheet<ExpProxyMode>(
                              context: context,
                              builder: (ctx) => SafeArea(
                                child: ListView(
                                  shrinkWrap: true,
                                  children: [
                                    ListTile(
                                      title: Text(context.l10n.expProxyModeLowLatency),
                                      subtitle: Text(context.l10n.expProxyModeLowLatencySub, style: const TextStyle(fontSize: 12)),
                                      trailing: _settings.expProxyMode == ExpProxyMode.isolateProxy ? const Icon(Icons.check) : null,
                                      onTap: () => Navigator.pop(ctx, ExpProxyMode.isolateProxy),
                                    ),
                                    ListTile(
                                      title: Text(context.l10n.expProxyModeThroughput),
                                      subtitle: Text(context.l10n.expProxyModeThroughputSub, style: const TextStyle(fontSize: 12)),
                                      trailing: _settings.expProxyMode == ExpProxyMode.nativeProxy ? const Icon(Icons.check) : null,
                                      onTap: () => Navigator.pop(ctx, ExpProxyMode.nativeProxy),
                                    ),
                                  ],
                                ),
                              ),
                            );
                            if (chosen != null) {
                              await _update(_settings.copyWith(expProxyMode: chosen));
                            }
                          },
                        ),
                      ],
                    ],
                  ),
                ),
              ],
            ),
    );
  }
}


