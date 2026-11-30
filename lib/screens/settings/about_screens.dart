import 'package:flutter/material.dart';

class LicensesScreen extends StatelessWidget {
  const LicensesScreen({super.key});

  static const _coreLibs = [
    (
      'media_kit / libmpv',
      '视频与音频播放核心内核（FFmpeg + mpv）',
      'MIT / LGPL-2.1+',
    ),
    (
      'dart_smb2 / libsmb2',
      'SMB 2.0 / 3.0 / 3.1.1 网络共享协议与 AES-GCM 加密传输',
      'BSD-3-Clause / LGPL-2.1',
    ),
    (
      'ffmpeg_kit_flutter_new (FFmpeg)',
      '视频单关键帧极速缩略图抽取与流探测（libavformat + libavcodec + libswscale）',
      'LGPL-3.0 / GPL-3.0',
    ),
    (
      'fc_native_video_thumbnail',
      '本地视频原生缩略图快速提取',
      'BSD-3-Clause',
    ),
    (
      'archive & image',
      'CBZ / ZIP 流式漫画解析与图像锐化卷积滤镜',
      'MIT / Apache-2.0',
    ),
    (
      'flutter_secure_storage',
      'Android Keystore 硬件级 SMB 凭据密文存储',
      'BSD-3-Clause',
    ),
  ];

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('开源许可')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Text('核心功能开源库（置顶）', style: Theme.of(context).textTheme.titleSmall),
          const SizedBox(height: 8),
          Card(
            child: Column(
              children: [
                for (int i = 0; i < _coreLibs.length; i++) ...[
                  if (i > 0) const Divider(height: 1),
                  ListTile(
                    title: Text(
                      _coreLibs[i].$1,
                      style: const TextStyle(fontWeight: FontWeight.w600),
                    ),
                    subtitle: Text('${_coreLibs[i].$2}\n协议：${_coreLibs[i].$3}'),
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
              applicationName: 'SMB Video Player',
              applicationVersion: '1.0.0',
            ),
            icon: const Icon(Icons.list_alt_rounded),
            label: const Text('查看全部依赖完整开源许可'),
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
    return Scaffold(
      appBar: AppBar(title: const Text('关于')),
      body: ListView(
        padding: const EdgeInsets.all(20),
        children: const [
          Card(
            child: Padding(
              padding: EdgeInsets.all(20),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'SMB Video Player',
                    style: TextStyle(fontSize: 20, fontWeight: FontWeight.bold),
                  ),
                  SizedBox(height: 6),
                  Text('版本：1.0.0'),
                  SizedBox(height: 12),
                  Text('轻量级安卓本地与 SMB 2.0 / 3.0 / 3.1.1 媒体及漫画播放器。'),
                  SizedBox(height: 8),
                  Text('内核：libmpv (media_kit) + libsmb2 (dart_smb2)'),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}
