import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../l10n/l10n_ext.dart';
import '../../services/app_logger.dart';
import '../../services/player_self_test.dart';

class LogSettingsScreen extends StatefulWidget {
  const LogSettingsScreen({super.key});

  @override
  State<LogSettingsScreen> createState() => _LogSettingsScreenState();
}

class _LogSettingsScreenState extends State<LogSettingsScreen> {
  bool _enabled = AppLogger.instance.enabled;
  bool _selfTestEnabled = false;

  @override
  void initState() {
    super.initState();
    PlayerSelfTest.isEnabled().then((v) {
      if (mounted) setState(() => _selfTestEnabled = v);
    });
  }

  Future<void> _export() async {
    try {
      final path = await AppLogger.instance.exportToTxtFile();
      if (!mounted) return;
      await showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(context.l10n.logExportedTitle),
          content: SelectableText(context.l10n.logExportedPath(path)),
          actions: [
            TextButton(
              onPressed: () {
                Clipboard.setData(ClipboardData(text: path));
                Navigator.pop(ctx);
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(content: Text(context.l10n.logCopiedPath)),
                );
              },
              child: Text(context.l10n.copyPathBtn),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx),
              child: Text(context.l10n.okBtn),
            ),
          ],
        ),
      );
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(context.l10n.exportFailed(e.toString()))),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final lines = AppLogger.instance.lines;
    return Scaffold(
      appBar: AppBar(
        title: Text(context.l10n.logSettingsTitle),
        actions: [
          IconButton(
            icon: const Icon(Icons.refresh),
            tooltip: context.l10n.refreshTooltip,
            onPressed: () => setState(() {}),
          ),
          IconButton(
            icon: const Icon(Icons.delete_outline),
            tooltip: context.l10n.clearTooltip,
            onPressed: () {
              AppLogger.instance.clear();
              setState(() {});
            },
          ),
          IconButton(
            icon: const Icon(Icons.file_download_outlined),
            tooltip: context.l10n.exportTxtTooltip,
            onPressed: _export,
          ),
        ],
      ),
      body: Column(
        children: [
          SwitchListTile(
            title: Text(context.l10n.logEnableRecTitle),
            subtitle: Text(context.l10n.logEnableRecSub),
            value: _enabled,
            onChanged: (v) async {
              await AppLogger.instance.setEnabled(v);
              if (mounted) setState(() => _enabled = v);
            },
          ),
          const Divider(height: 1),
          SwitchListTile(
            title: const Text('播放器自动测试模式'),
            subtitle: const Text(
              '开启后，点击播放 SMB 视频会自动执行全量内核自检（首帧/硬解零拷贝/横竖屏/字幕参数/Seek/倍速/音字幕轨/ffmpeg-kit），完成后弹窗提示抓日志。',
            ),
            value: _selfTestEnabled,
            onChanged: (v) async {
              await PlayerSelfTest.setEnabled(v);
              if (mounted) setState(() => _selfTestEnabled = v);
            },
          ),
          const Divider(height: 1),
          Expanded(
            child: lines.isEmpty
                ? Center(
                    child: Text(
                      _enabled ? context.l10n.logNoEntriesEnabled : context.l10n.logNotEnabled,
                      style: Theme.of(context).textTheme.bodyMedium,
                    ),
                  )
                : ListView.builder(
                    padding: const EdgeInsets.all(12),
                    itemCount: lines.length,
                    itemBuilder: (_, i) => SelectableText(
                      lines[i],
                      style: const TextStyle(
                        fontFamily: 'monospace',
                        fontSize: 11,
                        height: 1.35,
                      ),
                    ),
                  ),
          ),
        ],
      ),
    );
  }
}


