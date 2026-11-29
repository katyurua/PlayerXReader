import 'package:flutter/material.dart';
import '../models/gesture_settings.dart';
import '../models/playback_settings.dart';
import '../models/playback_settings.dart';

class SettingsScreen extends StatelessWidget {
  const SettingsScreen({super.key});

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
                  subtitle: const Text('查看第三方开源组件许可协议'),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => showLicensePage(
                    context: context,
                    applicationName: 'SMB Video Player',
                    applicationVersion: '1.0.0',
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
              child: Text(
                title,
                style: Theme.of(context).textTheme.titleMedium,
              ),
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
    if (chosen != null) {
      onSelected(chosen);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('手势设置'),
        actions: [
          TextButton(
            onPressed: () async {
              await _update(const GestureSettings());
              if (mounted) {
                ScaffoldMessenger.of(context).showSnackBar(
                  const SnackBar(content: Text('已恢复默认手势设置')),
                );
              }
            },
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
        child: Column(
          mainAxisSize: MainAxisSize.min,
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
                          options: const [8, 16, 32, 64, 128],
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
                  Text('轻量级安卓本地与 SMB 2.0 / 3.0 / 3.1.1 网络视频播放器。'),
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
