import 'package:flutter/material.dart';
import '../models/gesture_settings.dart';

class SettingsScreen extends StatefulWidget {
  const SettingsScreen({super.key});

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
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
        title: const Text('手势与播放设置'),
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
