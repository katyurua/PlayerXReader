import 'package:flutter/material.dart';
import '../models/browser_settings.dart';
import '../models/comic_settings.dart';
import '../models/gesture_settings.dart';
import '../models/playback_settings.dart';
import '../services/media_history_service.dart';
import '../services/app_logger.dart';
import 'package:flutter/services.dart';
import '../services/app_logger.dart';
import '../services/streaming_zip_reader.dart';
import '../services/thumbnail_service.dart';
import '../models/smb_settings.dart';
import '../services/smb_service.dart';
import '../services/smb_stream_proxy.dart';
import '../services/app_logger.dart';
import 'package:flutter/services.dart';
import '../services/app_logger.dart';
import '../services/streaming_zip_reader.dart';
import '../services/thumbnail_service.dart';

class SettingsScreen extends StatelessWidget {
  const SettingsScreen({super.key});

  String _fmtBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }

  Future<void> _showClearCacheDialog(BuildContext context) async {
    final thumbBytes = await ThumbnailService.instance.getThumbnailCacheBytes();
    final videoBytes = SmbStreamProxy.instance.estimatedCacheBytes;
    final comicBytes = await StreamingZipReader.getDiskCacheBytes();
    if (!context.mounted) return;

    bool clearThumbs = true;
    bool clearVideo = true;
    bool clearComic = true;

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setModalState) => AlertDialog(
          title: const Text('清除缓存'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('缩略图缓存'),
                subtitle: Text(_fmtBytes(thumbBytes)),
                value: clearThumbs,
                onChanged: (v) => setModalState(() => clearThumbs = v ?? false),
              ),
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('视频缓存'),
                subtitle: Text(_fmtBytes(videoBytes)),
                value: clearVideo,
                onChanged: (v) => setModalState(() => clearVideo = v ?? false),
              ),
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('漫画磁盘缓存'),
                subtitle: Text(_fmtBytes(comicBytes)),
                value: clearComic,
                onChanged: (v) => setModalState(() => clearComic = v ?? false),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('清除'),
            ),
          ],
        ),
      ),
    );

    if (confirmed != true) return;
    if (clearThumbs) {
      await ThumbnailService.instance.clearThumbnailCache();
    }
    if (clearVideo) {
      SmbStreamProxy.instance.clearVideoCache();
    }
    if (clearComic) {
      await StreamingZipReader.clearDiskCache();
    }
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('已清除所选缓存')),
      );
    }
  }

  Future<void> _resetAllDefaults(BuildContext context) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('恢复默认设置'),
        content: const Text('将恢复手势设置、播放网络设置与 SMB 参数为默认值，已保存的 SMB 服务器不受影响。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('确认恢复'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    await const GestureSettings().save();
    await const PlaybackSettings().save();
    await const SmbSettings().save();
    await const ComicSettings().save();
    await const BrowserSettings().save();
    await SmbStreamProxy.instance.reloadSettings();
    await SmbService.instance.disconnectAll();
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('已恢复全部默认设置')),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('设置')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Card(
            child: Column(
              children: [
                ListTile(
                  leading: const Icon(Icons.touch_app_rounded),
                  title: const Text('手势设置'),
                  subtitle: const Text('自定义单击、双击、长按与滑动手势'),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => Navigator.push(
                    context,
                    MaterialPageRoute(
                      builder: (_) => const GestureSettingsScreen(),
                    ),
                  ),
                ),
                const Divider(height: 1),
                ListTile(
                  leading: const Icon(Icons.play_circle_outline_rounded),
                  title: const Text('播放设置'),
                  subtitle: const Text('网络缓冲、缓存大小与退出缓冲控制'),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => Navigator.push(
                    context,
                    MaterialPageRoute(
                      builder: (_) => const PlaybackSettingsScreen(),
                    ),
                  ),
                ),
                const Divider(height: 1),
                ListTile(
                  leading: const Icon(Icons.view_agenda_outlined),
                  title: const Text('列表与界面设置'),
                  subtitle: const Text('列表缩略图大小与行间距调节'),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => Navigator.push(
                    context,
                    MaterialPageRoute(
                      builder: (_) => const BrowserSettingsScreen(),
                    ),
                  ),
                ),
                const Divider(height: 1),
                ListTile(
                  leading: const Icon(Icons.menu_book_rounded),
                  title: const Text('漫画设置'),
                  subtitle: const Text('缩放算法、条漫分隔线与幻灯片间隔'),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => Navigator.push(
                    context,
                    MaterialPageRoute(
                      builder: (_) => const ComicSettingsScreen(),
                    ),
                  ),
                ),
                const Divider(height: 1),
                ListTile(
                  leading: const Icon(Icons.lan_outlined),
                  title: const Text('SMB 网络设置'),
                  subtitle: const Text('并发连接数、超时、预读块与加密参数'),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => Navigator.push(
                    context,
                    MaterialPageRoute(
                      builder: (_) => const SmbSettingsScreen(),
                    ),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 16),
          Card(
            child: Column(
              children: [
                ListTile(
                  leading: const Icon(Icons.bug_report_outlined),
                  title: const Text('调试日志'),
                  subtitle: const Text('开启日志记录、实时查看与导出 .txt'),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => Navigator.push(
                    context,
                    MaterialPageRoute(builder: (_) => const LogSettingsScreen()),
                  ),
                ),
                const Divider(height: 1),
                ListTile(
                  leading: const Icon(Icons.cleaning_services_outlined),
                  title: const Text('清除缓存'),
                  subtitle: const Text('选择清除缩略图或视频缓存'),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => _showClearCacheDialog(context),
                ),
                const Divider(height: 1),
                ListTile(
                  leading: const Icon(Icons.restore_rounded),
                  title: const Text('一键恢复默认设置'),
                  subtitle: const Text('重置手势、播放与 SMB 参数'),
                  onTap: () => _resetAllDefaults(context),
                ),
              ],
            ),
          ),
          const SizedBox(height: 16),
          Card(
            child: Column(
              children: [
                ListTile(
                  leading: const Icon(Icons.info_outline_rounded),
                  title: const Text('关于'),
                  subtitle: const Text('SMB Video Player v1.0.0'),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => Navigator.push(
                    context,
                    MaterialPageRoute(builder: (_) => const AboutScreen()),
                  ),
                ),
                const Divider(height: 1),
                ListTile(
                  leading: const Icon(Icons.description_outlined),
                  title: const Text('开源许可'),
                  subtitle: const Text('查看核心组件与全部三方库许可协议'),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => Navigator.push(
                    context,
                    MaterialPageRoute(builder: (_) => const LicensesScreen()),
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

class GestureSettingsScreen extends StatefulWidget {
  const GestureSettingsScreen({super.key});

  @override
  State<GestureSettingsScreen> createState() => _GestureSettingsScreenState();
}

class _GestureSettingsScreenState extends State<GestureSettingsScreen> {
  GestureSettings _settings = const GestureSettings();
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final loaded = await GestureSettings.load();
    if (mounted) {
      setState(() {
        _settings = loaded;
        _loading = false;
      });
    }
  }

  Future<void> _update(GestureSettings next) async {
    setState(() => _settings = next);
    await next.save();
  }

  Future<void> _pickAction({
    required String title,
    required GestureAction current,
    required List<GestureAction> options,
    required ValueChanged<GestureAction> onSelected,
  }) async {
    final chosen = await showModalBottomSheet<GestureAction>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: const EdgeInsets.all(16),
              child: Text(title, style: Theme.of(context).textTheme.titleMedium),
            ),
            const Divider(height: 1),
            ...options.map(
              (opt) => ListTile(
                title: Text(opt.label),
                trailing: opt == current
                    ? Icon(Icons.check,
                        color: Theme.of(context).colorScheme.primary)
                    : null,
                onTap: () => Navigator.pop(ctx, opt),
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
      appBar: AppBar(
        title: const Text('手势设置'),
        actions: [
          TextButton(
            onPressed: () => _update(const GestureSettings()),
            child: const Text('恢复默认'),
          ),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: const EdgeInsets.all(16),
              children: [
                Text('点击与长按手势',
                    style: Theme.of(context).textTheme.titleSmall),
                const SizedBox(height: 8),
                Card(
                  child: Column(
                    children: [
                      ListTile(
                        leading: const Icon(Icons.touch_app_outlined),
                        title: const Text('单击屏幕'),
                        subtitle: Text(_settings.singleTap.label),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () => _pickAction(
                          title: '单击屏幕',
                          current: _settings.singleTap,
                          options: const [
                            GestureAction.toggleControls,
                            GestureAction.playPause,
                            GestureAction.none,
                          ],
                          onSelected: (a) =>
                              _update(_settings.copyWith(singleTap: a)),
                        ),
                      ),
                      const Divider(height: 1),
                      ListTile(
                        leading: const Icon(Icons.ads_click_rounded),
                        title: const Text('双击左侧'),
                        subtitle: Text(_settings.doubleTapLeft.label),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () => _pickAction(
                          title: '双击左侧',
                          current: _settings.doubleTapLeft,
                          options: const [
                            GestureAction.playPause,
                            GestureAction.seekBackward10,
                            GestureAction.seekForward10,
                            GestureAction.toggleControls,
                            GestureAction.none,
                          ],
                          onSelected: (a) =>
                              _update(_settings.copyWith(doubleTapLeft: a)),
                        ),
                      ),
                      const Divider(height: 1),
                      ListTile(
                        leading: const Icon(Icons.ads_click_rounded),
                        title: const Text('双击右侧'),
                        subtitle: Text(_settings.doubleTapRight.label),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () => _pickAction(
                          title: '双击右侧',
                          current: _settings.doubleTapRight,
                          options: const [
                            GestureAction.playPause,
                            GestureAction.seekForward10,
                            GestureAction.seekBackward10,
                            GestureAction.toggleControls,
                            GestureAction.none,
                          ],
                          onSelected: (a) =>
                              _update(_settings.copyWith(doubleTapRight: a)),
                        ),
                      ),
                      const Divider(height: 1),
                      ListTile(
                        leading: const Icon(Icons.fast_forward_rounded),
                        title: const Text('长按屏幕'),
                        subtitle: Text(_settings.longPress.label),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () => _pickAction(
                          title: '长按屏幕',
                          current: _settings.longPress,
                          options: const [
                            GestureAction.speed2x,
                            GestureAction.speed1_5x,
                            GestureAction.none,
                          ],
                          onSelected: (a) =>
                              _update(_settings.copyWith(longPress: a)),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 20),
                Text('滑动手势', style: Theme.of(context).textTheme.titleSmall),
                const SizedBox(height: 8),
                Card(
                  child: Column(
                    children: [
                      ListTile(
                        leading: const Icon(Icons.brightness_6_outlined),
                        title: const Text('左侧上下滑动'),
                        subtitle: Text(_settings.leftVerticalDrag.label),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () => _pickAction(
                          title: '左侧上下滑动',
                          current: _settings.leftVerticalDrag,
                          options: const [
                            GestureAction.brightness,
                            GestureAction.volume,
                            GestureAction.none,
                          ],
                          onSelected: (a) =>
                              _update(_settings.copyWith(leftVerticalDrag: a)),
                        ),
                      ),
                      const Divider(height: 1),
                      ListTile(
                        leading: const Icon(Icons.volume_up_outlined),
                        title: const Text('右侧上下滑动'),
                        subtitle: Text(_settings.rightVerticalDrag.label),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () => _pickAction(
                          title: '右侧上下滑动',
                          current: _settings.rightVerticalDrag,
                          options: const [
                            GestureAction.volume,
                            GestureAction.brightness,
                            GestureAction.none,
                          ],
                          onSelected: (a) =>
                              _update(_settings.copyWith(rightVerticalDrag: a)),
                        ),
                      ),
                      const Divider(height: 1),
                      ListTile(
                        leading: const Icon(Icons.swipe_rounded),
                        title: const Text('任意位置左右滑动'),
                        subtitle: Text(_settings.horizontalDrag.label),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () => _pickAction(
                          title: '任意位置左右滑动',
                          current: _settings.horizontalDrag,
                          options: const [
                            GestureAction.seekTimeline,
                            GestureAction.none,
                          ],
                          onSelected: (a) =>
                              _update(_settings.copyWith(horizontalDrag: a)),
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

class PlaybackSettingsScreen extends StatefulWidget {
  const PlaybackSettingsScreen({super.key});

  @override
  State<PlaybackSettingsScreen> createState() => _PlaybackSettingsScreenState();
}

class _PlaybackSettingsScreenState extends State<PlaybackSettingsScreen> {
  PlaybackSettings _settings = const PlaybackSettings();
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final loaded = await PlaybackSettings.load();
    if (mounted) {
      setState(() {
        _settings = loaded;
        _loading = false;
      });
    }
  }

  Future<void> _update(PlaybackSettings next) async {
    setState(() => _settings = next);
    await next.save();
  }

  Future<void> _pickIntOption({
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

  Future<void> _editLanguagePreference({
    required String title,
    required String current,
    required String exampleHint,
    required Future<void> Function(String) onSaved,
  }) async {
    final ctrl = TextEditingController(text: current);
    const presets = [
      ('chi', '中文'),
      ('jpn', '日语'),
      ('eng', '英语'),
      ('kor', '韩语'),
      ('fre', '法语'),
      ('ger', '德语'),
      ('rus', '俄语'),
      ('spa', '西语'),
    ];
    final result = await showDialog<String>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) {
          final activeCodes = PlaybackSettings.parseLanguageCodes(ctrl.text);
          return AlertDialog(
            title: Text(title),
            content: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    '支持 MKVToolNix / ISO 639-2 标准语言代码（如 eng、chi、jpn），多个语言用逗号分隔，按优先级从左到右匹配：',
                    style: TextStyle(fontSize: 12.5, color: Colors.white70),
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: ctrl,
                    decoration: InputDecoration(
                      hintText: exampleHint,
                      border: const OutlineInputBorder(),
                      isDense: true,
                    ),
                    onChanged: (_) => setDialogState(() {}),
                  ),
                  const SizedBox(height: 12),
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: presets.map((p) {
                      final code = p.$1;
                      final label = p.$2;
                      final selected = activeCodes.contains(code);
                      return FilterChip(
                        label: Text('$code ($label)'),
                        selected: selected,
                        onSelected: (on) {
                          final list = PlaybackSettings.parseLanguageCodes(ctrl.text);
                          if (on) {
                            if (!list.contains(code)) list.add(code);
                          } else {
                            list.remove(code);
                          }
                          ctrl.text = list.join(',');
                          setDialogState(() {});
                        },
                      );
                    }).toList(),
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx, ''),
                child: const Text('清空'),
              ),
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: () {
                  final normalized =
                      PlaybackSettings.parseLanguageCodes(ctrl.text).join(',');
                  Navigator.pop(ctx, normalized);
                },
                child: const Text('保存'),
              ),
            ],
          );
        },
      ),
    );
    ctrl.dispose();
    if (result != null) {
      await onSaved(result);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('播放设置')),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: const EdgeInsets.all(16),
              children: [
                Text('网络设置', style: Theme.of(context).textTheme.titleSmall),
                const SizedBox(height: 8),
                Card(
                  child: Column(
                    children: [
                      ListTile(
                        leading: const Icon(Icons.timer_outlined),
                        title: const Text('缓冲大小（秒）'),
                        subtitle: Text('${_settings.cacheSeconds} 秒'),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () => _pickIntOption(
                          title: '缓冲大小（秒）',
                          options: const [5, 10, 15, 30, 60],
                          current: _settings.cacheSeconds,
                          unit: '秒',
                          onSelected: (v) =>
                              _update(_settings.copyWith(cacheSeconds: v)),
                        ),
                      ),
                      const Divider(height: 1),
                      ListTile(
                        leading: const Icon(Icons.memory_rounded),
                        title: const Text('缓存大小（MB）'),
                        subtitle: Text('${_settings.bufferSizeMb} MB'),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () => _pickIntOption(
                          title: '缓存大小（MB）',
                          options: PlaybackSettings.bufferSizeOptionsMb,
                          current: _settings.bufferSizeMb,
                          unit: 'MB',
                          onSelected: (v) =>
                              _update(_settings.copyWith(bufferSizeMb: v)),
                        ),
                      ),
                      const Divider(height: 1),
                      SwitchListTile(
                        secondary: const Icon(Icons.stop_circle_outlined),
                        title: const Text('退出播放视频时立即停止缓冲'),
                        subtitle: const Text('返回目录时立刻释放网络与解码缓冲'),
                        value: _settings.stopBufferOnExit,
                        onChanged: (v) =>
                            _update(_settings.copyWith(stopBufferOnExit: v)),
                      ),
                      const Divider(height: 1),
                      ListTile(
                        leading: const Icon(Icons.photo_library_outlined),
                        title: const Text('缩略图提取并发数'),
                        subtitle: Text('${_settings.thumbnailConcurrency} 路（默认 1 路，低带宽占用）'),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () => _pickIntOption(
                          title: '缩略图提取并发数',
                          options: const [1, 2, 3],
                          current: _settings.thumbnailConcurrency,
                          unit: '路',
                          onSelected: (v) async {
                            ThumbnailService.instance.setMaxWorkers(v);
                            await _update(
                              _settings.copyWith(thumbnailConcurrency: v),
                            );
                          },
                        ),
                      ),
                      const Divider(height: 1),
                      ListTile(
                        leading: const Icon(Icons.audiotrack_outlined),
                        title: const Text('偏好音频语言'),
                        subtitle: Text(
                          _settings.preferredAudioLangs.isEmpty
                              ? '未指定（使用默认音轨）'
                              : _settings.preferredAudioLangs,
                        ),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () => _editLanguagePreference(
                          title: '偏好音频语言',
                          current: _settings.preferredAudioLangs,
                          exampleHint: '例如: jpn,chi,eng',
                          onSaved: (v) => _update(
                            _settings.copyWith(preferredAudioLangs: v),
                          ),
                        ),
                      ),
                      const Divider(height: 1),
                      ListTile(
                        leading: const Icon(Icons.subtitles_outlined),
                        title: const Text('偏好字幕语言'),
                        subtitle: Text(
                          _settings.preferredSubtitleLangs.isEmpty
                              ? '未指定（使用默认字幕）'
                              : _settings.preferredSubtitleLangs,
                        ),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () => _editLanguagePreference(
                          title: '偏好字幕语言',
                          current: _settings.preferredSubtitleLangs,
                          exampleHint: '例如: chi,zho,eng',
                          onSaved: (v) => _update(
                            _settings.copyWith(preferredSubtitleLangs: v),
                          ),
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
      appBar: AppBar(title: const Text('SMB 网络设置')),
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
                        title: const Text('并发连接数 (Workers)'),
                        subtitle: Text('${_settings.workers} 个独立 Isolate 连接'),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () => _pickInt(
                          title: '并发连接数',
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


class ComicSettingsScreen extends StatefulWidget {
  const ComicSettingsScreen({super.key});

  @override
  State<ComicSettingsScreen> createState() => _ComicSettingsScreenState();
}

class _ComicSettingsScreenState extends State<ComicSettingsScreen> {
  ComicSettings _settings = const ComicSettings();
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final loaded = await ComicSettings.load();
    if (mounted) {
      setState(() {
        _settings = loaded;
        _loading = false;
      });
    }
  }

  Future<void> _update(ComicSettings next) async {
    setState(() => _settings = next);
    await next.save();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('漫画设置')),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: const EdgeInsets.all(16),
              children: [
                Card(
                  child: Column(
                    children: [
                      ListTile(
                        leading: const Icon(Icons.high_quality_outlined),
                        title: const Text('图片缩放算法'),
                        subtitle: Text(_settings.scaleAlgorithm.label),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () async {
                          final chosen =
                              await showModalBottomSheet<ComicScaleAlgorithm>(
                            context: context,
                            builder: (ctx) => SafeArea(
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: ComicScaleAlgorithm.values
                                    .map(
                                      (alg) => ListTile(
                                        title: Text(alg.label),
                                        trailing: _settings.scaleAlgorithm == alg
                                            ? const Icon(Icons.check)
                                            : null,
                                        onTap: () => Navigator.pop(ctx, alg),
                                      ),
                                    )
                                    .toList(),
                              ),
                            ),
                          );
                          if (chosen != null) {
                            await _update(
                                _settings.copyWith(scaleAlgorithm: chosen));
                          }
                        },
                      ),
                      const Divider(height: 1),
                      Padding(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 16, vertical: 10),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                                '条漫黑线宽度：${_settings.verticalDividerPx} px'),
                            Slider(
                              value: _settings.verticalDividerPx.toDouble(),
                              min: 1,
                              max: 10,
                              divisions: 9,
                              label: '${_settings.verticalDividerPx} px',
                              onChanged: (v) => _update(_settings.copyWith(
                                  verticalDividerPx: v.round())),
                            ),
                          ],
                        ),
                      ),
                      const Divider(height: 1),
                      Padding(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 16, vertical: 10),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                                '幻灯片自动翻页间隔：${_settings.slideshowSeconds} 秒'),
                            Slider(
                              value: _settings.slideshowSeconds.toDouble(),
                              min: 1,
                              max: 60,
                              divisions: 59,
                              label: '${_settings.slideshowSeconds} 秒',
                              onChanged: (v) => _update(_settings.copyWith(
                                  slideshowSeconds: v.round())),
                            ),
                          ],
                        ),
                      ),
                      const Divider(height: 1),
                      Padding(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 16, vertical: 10),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text('预读缓存页数（下一张图片）：${_settings.prefetchPages} 页'),
                            Slider(
                              value: _settings.prefetchPages.toDouble(),
                              min: 1,
                              max: 15,
                              divisions: 14,
                              label: '${_settings.prefetchPages} 页',
                              onChanged: (v) => _update(
                                  _settings.copyWith(prefetchPages: v.round())),
                            ),
                          ],
                        ),
                      ),
                      const Divider(height: 1),
                      ListTile(
                        leading: const Icon(Icons.memory_rounded),
                        title: const Text('漫画独立缓存大小'),
                        subtitle: Text('${_settings.cacheSizeMb} MB'),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () async {
                          final chosen = await showModalBottomSheet<int>(
                            context: context,
                            builder: (ctx) => SafeArea(
                              child: ListView(
                                shrinkWrap: true,
                                children: ComicSettings.cacheSizeOptionsMb
                                    .map(
                                      (mb) => ListTile(
                                        title: Text('$mb MB'),
                                        trailing: _settings.cacheSizeMb == mb
                                            ? const Icon(Icons.check)
                                            : null,
                                        onTap: () => Navigator.pop(ctx, mb),
                                      ),
                                    )
                                    .toList(),
                              ),
                            ),
                          );
                          if (chosen != null) {
                            await _update(_settings.copyWith(cacheSizeMb: chosen));
                          }
                        },
                      ),
                      const Divider(height: 1),
                      SwitchListTile(
                        secondary: const Icon(Icons.auto_fix_high_outlined),
                        title: const Text('锐化滤镜'),
                        subtitle: const Text('手动开启图片锐化增强'),
                        value: _settings.sharpenEnabled,
                        onChanged: (v) =>
                            _update(_settings.copyWith(sharpenEnabled: v)),
                      ),
                      if (_settings.sharpenEnabled) ...[
                        ListTile(
                          title: const Text('锐化滤镜类型'),
                          subtitle: Text(_settings.sharpenFilter.label),
                          trailing: const Icon(Icons.chevron_right),
                          onTap: () async {
                            final chosen =
                                await showModalBottomSheet<ComicSharpenFilter>(
                              context: context,
                              builder: (ctx) => SafeArea(
                                child: Column(
                                  mainAxisSize: MainAxisSize.min,
                                  children: ComicSharpenFilter.values
                                      .map(
                                        (f) => ListTile(
                                          title: Text(f.label),
                                          trailing: _settings.sharpenFilter == f
                                              ? const Icon(Icons.check)
                                              : null,
                                          onTap: () => Navigator.pop(ctx, f),
                                        ),
                                      )
                                      .toList(),
                                ),
                              ),
                            );
                            if (chosen != null) {
                              await _update(
                                  _settings.copyWith(sharpenFilter: chosen));
                            }
                          },
                        ),
                        Padding(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 16, vertical: 8),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                  '锐化程度：${_settings.sharpenStrength.toStringAsFixed(1)}'),
                              Slider(
                                value: _settings.sharpenStrength,
                                min: 0.1,
                                max: 2.0,
                                divisions: 19,
                                label:
                                    _settings.sharpenStrength.toStringAsFixed(1),
                                onChanged: (v) => _update(
                                    _settings.copyWith(sharpenStrength: v)),
                              ),
                            ],
                          ),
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


class BrowserSettingsScreen extends StatefulWidget {
  const BrowserSettingsScreen({super.key});

  @override
  State<BrowserSettingsScreen> createState() => _BrowserSettingsScreenState();
}

class _BrowserSettingsScreenState extends State<BrowserSettingsScreen> {
  BrowserSettings _settings = const BrowserSettings();
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final loaded = await BrowserSettings.load();
    if (mounted) {
      setState(() {
        _settings = loaded;
        _loading = false;
      });
    }
  }

  Future<void> _update(BrowserSettings next) async {
    setState(() => _settings = next);
    await next.save();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('列表与界面设置')),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: const EdgeInsets.all(16),
              children: [
                Card(
                  child: Column(
                    children: [
                      Padding(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 16, vertical: 10),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              '列表缩略图宽度：${_settings.listThumbWidth.round()} px（高 ${_settings.listThumbHeight.round()} px）',
                            ),
                            Slider(
                              value: _settings.listThumbWidth,
                              min: 80,
                              max: 150,
                              divisions: 14,
                              label: '${_settings.listThumbWidth.round()} px',
                              onChanged: (v) => _update(
                                _settings.copyWith(listThumbWidth: v),
                              ),
                            ),
                          ],
                        ),
                      ),
                      const Divider(height: 1),
                      Padding(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 16, vertical: 10),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              '列表行上下间距（到分割线）：${_settings.listVerticalPadding.round()} px',
                            ),
                            Slider(
                              value: _settings.listVerticalPadding,
                              min: 0,
                              max: 16,
                              divisions: 16,
                              label: '${_settings.listVerticalPadding.round()} px',
                              onChanged: (v) => _update(
                                _settings.copyWith(listVerticalPadding: v),
                              ),
                            ),
                          ],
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
