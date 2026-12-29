import 'package:flutter/material.dart';
import '../../l10n/l10n_ext.dart';
import '../../services/app_version_service.dart';

class LicensesScreen extends StatelessWidget {
  const LicensesScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final coreLibs = [
      ('media_kit / libmpv', l.libMediaKitDesc, 'MIT / LGPL-2.1+'),
      ('AndroidX Media3 (ExoPlayer 1.11.2)', '音乐播放引擎（Gapless 无缝队列 / 交叉淡化 / EBU R128 响度归一化）', 'Apache-2.0'),
      ('libsmb2 (Android NDK)', l.libSmb2Desc, 'BSD-3-Clause / LGPL-2.1'),
      ('ffmpeg_kit_flutter_new (FFmpeg)', l.libFfmpegKitDesc, 'LGPL-3.0 / GPL-3.0'),
      ('archive & image', l.libArchiveImageDesc, 'MIT / Apache-2.0'),
      ('webview_flutter', 'WebView 条漫渲染引擎', 'BSD-3-Clause'),
      ('sqflite & flutter_secure_storage', l.libSecureStorageDesc, 'BSD-2-Clause / BSD-3-Clause'),
    ];

    return Scaffold(
      appBar: AppBar(title: Text(l.licensesTitle)),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Text(l.coreLibsSection, style: Theme.of(context).textTheme.titleSmall),
          const SizedBox(height: 8),
          Card(
            child: Column(
              children: [
                for (int i = 0; i < coreLibs.length; i++) ...[
                  if (i > 0) const Divider(height: 1),
                  ListTile(
                    title: Text(
                      coreLibs[i].$1,
                      style: const TextStyle(fontWeight: FontWeight.w600),
                    ),
                    subtitle: Text(
                      '${coreLibs[i].$2}\n${l.licensePrefix(coreLibs[i].$3)}',
                    ),
                    isThreeLine: true,
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(height: 16),
          FilledButton.tonalIcon(
            onPressed: () => showLicensePage(
              context: context,
              applicationName: 'PlayerXReader',
              applicationVersion: AppVersionService.instance.version,
            ),
            icon: const Icon(Icons.list_alt_rounded),
            label: Text(l.viewAllLicensesBtn),
          ),
        ],
      ),
    );
  }
}

class AboutScreen extends StatelessWidget {
  const AboutScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    return Scaffold(
      appBar: AppBar(title: Text(l.aboutTitle)),
      body: ListView(
        padding: const EdgeInsets.all(20),
        children: [
          const SizedBox(height: 12),
          const Icon(Icons.play_circle_fill_rounded,
              size: 72, color: Color(0xFF4F8EF7)),
          const SizedBox(height: 12),
          const Center(
            child: Text(
              'PlayerXReader',
              style: TextStyle(fontSize: 22, fontWeight: FontWeight.bold),
            ),
          ),
          const SizedBox(height: 4),
          Center(
            child: Text(l.aboutVersion(AppVersionService.instance.version), style: const TextStyle(color: Colors.white70)),
          ),
          const SizedBox(height: 20),
          Text(l.aboutSummary),
          const SizedBox(height: 8),
          Text(
            l.aboutKernel,
            style: const TextStyle(color: Colors.white70, fontSize: 13),
          ),
        ],
      ),
    );
  }
}
