import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../services/app_logger.dart';

class LogSettingsScreen extends StatefulWidget {
  const LogSettingsScreen({super.key});

  @override
  State<LogSettingsScreen> createState() => _LogSettingsScreenState();
}

class _LogSettingsScreenState extends State<LogSettingsScreen> {
  bool _enabled = AppLogger.instance.enabled;

  Future<void> _export() async {
    try {
      final path = await AppLogger.instance.exportToTxtFile();
      if (!mounted) return;
      await showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('日志已导出'),
          content: SelectableText('保存路径：\n$path'),
          actions: [
            TextButton(
              onPressed: () {
                Clipboard.setData(ClipboardData(text: path));
                Navigator.pop(ctx);
                ScaffoldMessenger.of(context).showSnackBar(
                  const SnackBar(content: Text('已复制路径')),
                );
              },
              child: const Text('复制路径'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('确定'),
            ),
          ],
        ),
      );
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('导出失败: $e')),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final lines = AppLogger.instance.lines;
    return Scaffold(
      appBar: AppBar(
        title: const Text('调试日志'),
        actions: [
          IconButton(
            icon: const Icon(Icons.refresh),
            tooltip: '刷新',
            onPressed: () => setState(() {}),
          ),
          IconButton(
            icon: const Icon(Icons.delete_outline),
            tooltip: '清空',
            onPressed: () {
              AppLogger.instance.clear();
              setState(() {});
            },
          ),
          IconButton(
            icon: const Icon(Icons.file_download_outlined),
            tooltip: '导出为 .txt',
            onPressed: _export,
          ),
        ],
      ),
      body: Column(
        children: [
          SwitchListTile(
            title: const Text('开启调试日志记录'),
            subtitle: const Text('默认关闭；开启后将记录缩略图与播放调度日志'),
            value: _enabled,
            onChanged: (v) async {
              await AppLogger.instance.setEnabled(v);
              if (mounted) setState(() => _enabled = v);
            },
          ),
          const Divider(height: 1),
          Expanded(
            child: lines.isEmpty
                ? Center(
                    child: Text(
                      _enabled ? '暂无日志，返回目录或播放视频即可产生日志' : '日志记录未开启',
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


