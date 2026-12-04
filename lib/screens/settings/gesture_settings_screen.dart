import 'package:flutter/material.dart';

import '../../l10n/l10n_ext.dart';
import '../../models/gesture_settings.dart';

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
                title: Text(opt.l10nLabel(context.l10n)),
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
        title: Text(context.l10n.gestureSettingsTitle),
        actions: [
          TextButton(
            onPressed: () => _update(const GestureSettings()),
            child: Text(context.l10n.resetDefaultsBtn),
          ),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: const EdgeInsets.all(16),
              children: [
                Text(context.l10n.gestureTapSection,
                    style: Theme.of(context).textTheme.titleSmall),
                const SizedBox(height: 8),
                Card(
                  child: Column(
                    children: [
                      ListTile(
                        leading: const Icon(Icons.touch_app_outlined),
                        title: Text(context.l10n.gestureSingleTap),
                        subtitle: Text(_settings.singleTap.l10nLabel(context.l10n)),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () => _pickAction(
                          title: context.l10n.gestureSingleTap,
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
                        title: Text(context.l10n.gestureDoubleTapLeft),
                        subtitle: Text(_settings.doubleTapLeft.l10nLabel(context.l10n)),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () => _pickAction(
                          title: context.l10n.gestureDoubleTapLeft,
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
                        title: Text(context.l10n.gestureDoubleTapRight),
                        subtitle: Text(_settings.doubleTapRight.l10nLabel(context.l10n)),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () => _pickAction(
                          title: context.l10n.gestureDoubleTapRight,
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
                        title: Text(context.l10n.gestureLongPress),
                        subtitle: Text(_settings.longPress.l10nLabel(context.l10n)),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () => _pickAction(
                          title: context.l10n.gestureLongPress,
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
                Text(context.l10n.gestureSwipeSection, style: Theme.of(context).textTheme.titleSmall),
                const SizedBox(height: 8),
                Card(
                  child: Column(
                    children: [
                      ListTile(
                        leading: const Icon(Icons.brightness_6_outlined),
                        title: Text(context.l10n.gestureLeftVertical),
                        subtitle: Text(_settings.leftVerticalDrag.l10nLabel(context.l10n)),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () => _pickAction(
                          title: context.l10n.gestureLeftVertical,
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
                        title: Text(context.l10n.gestureRightVertical),
                        subtitle: Text(_settings.rightVerticalDrag.l10nLabel(context.l10n)),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () => _pickAction(
                          title: context.l10n.gestureRightVertical,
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
                        title: Text(context.l10n.gestureHorizAny),
                        subtitle: Text(_settings.horizontalDrag.l10nLabel(context.l10n)),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () => _pickAction(
                          title: context.l10n.gestureHorizAny,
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

