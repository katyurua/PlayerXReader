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

  String _actionLabel(BuildContext context, GestureAction a) {
    if (a == GestureAction.seekBackward10) {
      return context.l10n.gestureSeekBackwardSec(_settings.doubleTapSeekSeconds);
    }
    if (a == GestureAction.seekForward10) {
      return context.l10n.gestureSeekForwardSec(_settings.doubleTapSeekSeconds);
    }
    return a.l10nLabel(context.l10n);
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
                title: Text(_actionLabel(context, opt)),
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
                        subtitle: Text(_actionLabel(context, _settings.doubleTapLeft)),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () => _pickAction(
                          title: context.l10n.gestureDoubleTapLeft,
                          current: _settings.doubleTapLeft,
                          options: const [
                            GestureAction.seekBackward10,
                            GestureAction.seekForward10,
                            GestureAction.playPause,
                            GestureAction.toggleControls,
                            GestureAction.none,
                          ],
                          onSelected: (a) =>
                              _update(_settings.copyWith(doubleTapLeft: a)),
                        ),
                      ),
                      const Divider(height: 1),
                      ListTile(
                        leading: const Icon(Icons.center_focus_strong_rounded),
                        title: Text(context.l10n.gestureDoubleTapCenter),
                        subtitle: Text(_actionLabel(context, _settings.doubleTapCenter)),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () => _pickAction(
                          title: context.l10n.gestureDoubleTapCenter,
                          current: _settings.doubleTapCenter,
                          options: const [
                            GestureAction.playPause,
                            GestureAction.seekBackward10,
                            GestureAction.seekForward10,
                            GestureAction.toggleControls,
                            GestureAction.none,
                          ],
                          onSelected: (a) =>
                              _update(_settings.copyWith(doubleTapCenter: a)),
                        ),
                      ),
                      const Divider(height: 1),
                      ListTile(
                        leading: const Icon(Icons.ads_click_rounded),
                        title: Text(context.l10n.gestureDoubleTapRight),
                        subtitle: Text(_actionLabel(context, _settings.doubleTapRight)),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () => _pickAction(
                          title: context.l10n.gestureDoubleTapRight,
                          current: _settings.doubleTapRight,
                          options: const [
                            GestureAction.seekForward10,
                            GestureAction.seekBackward10,
                            GestureAction.playPause,
                            GestureAction.toggleControls,
                            GestureAction.none,
                          ],
                          onSelected: (a) =>
                              _update(_settings.copyWith(doubleTapRight: a)),
                        ),
                      ),
                      const Divider(height: 1),
                      Padding(
                        padding: const EdgeInsets.fromLTRB(16, 10, 16, 4),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              mainAxisAlignment: MainAxisAlignment.spaceBetween,
                              children: [
                                Text(context.l10n.gestureDoubleTapSideWidth),
                                Text(
                                  context.l10n.gestureDoubleTapZoneValue(_settings.doubleTapSideWidthPercent, 100 - _settings.doubleTapSideWidthPercent * 2),
                                  style: Theme.of(context).textTheme.bodySmall,
                                ),
                              ],
                            ),
                            Slider(
                              value: _settings.doubleTapSideWidthPercent.toDouble(),
                              min: 10,
                              max: 45,
                              divisions: 7,
                              label: '${_settings.doubleTapSideWidthPercent}%',
                              onChanged: (v) => setState(() {
                                _settings = _settings.copyWith(
                                  doubleTapSideWidthPercent: v.round(),
                                );
                              }),
                              onChangeEnd: (v) => _update(
                                _settings.copyWith(
                                  doubleTapSideWidthPercent: v.round(),
                                ),
                              ),
                            ),
                            Row(
                              mainAxisAlignment: MainAxisAlignment.spaceBetween,
                              children: [
                                Text(context.l10n.gestureDoubleTapSeekSeconds),
                                Text(
                                  '${_settings.doubleTapSeekSeconds} 秒',
                                  style: Theme.of(context).textTheme.bodySmall,
                                ),
                              ],
                            ),
                            Slider(
                              value: _settings.doubleTapSeekSeconds.toDouble(),
                              min: 5,
                              max: 120,
                              divisions: 23,
                              label: '${_settings.doubleTapSeekSeconds}s',
                              onChanged: (v) => setState(() {
                                _settings = _settings.copyWith(
                                  doubleTapSeekSeconds: v.round(),
                                );
                              }),
                              onChangeEnd: (v) => _update(
                                _settings.copyWith(
                                  doubleTapSeekSeconds: v.round(),
                                ),
                              ),
                            ),
                          ],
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
                      if (_settings.horizontalDrag == GestureAction.seekTimeline) ...[
                        const Divider(height: 1),
                        ListTile(
                          leading: const Icon(Icons.tune_rounded),
                          title: const Text('左右滑动 Seek 时间上限模式'),
                          subtitle: Text(
                            _settings.horizontalSeekLimitMode ==
                                    HorizontalSeekLimitMode.fixedSeconds
                                ? '固定秒数上限'
                                : '按视频总时长百分比（默认 10%）',
                          ),
                          trailing: const Icon(Icons.chevron_right),
                          onTap: () async {
                            final chosen =
                                await showModalBottomSheet<HorizontalSeekLimitMode>(
                              context: context,
                              builder: (ctx) => SafeArea(
                                child: Column(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    const Padding(
                                      padding: EdgeInsets.all(16),
                                      child: Text('左右滑动 Seek 时间上限模式'),
                                    ),
                                    const Divider(height: 1),
                                    ListTile(
                                      title: const Text('按视频总时长百分比'),
                                      subtitle: const Text('默认 10%，适配长短不同的视频'),
                                      trailing: _settings.horizontalSeekLimitMode ==
                                              HorizontalSeekLimitMode.percentOfDuration
                                          ? Icon(Icons.check,
                                              color: Theme.of(context).colorScheme.primary)
                                          : null,
                                      onTap: () => Navigator.pop(
                                          ctx, HorizontalSeekLimitMode.percentOfDuration),
                                    ),
                                    ListTile(
                                      title: const Text('固定秒数上限'),
                                      subtitle: const Text('无论视频多长，单次横滑最多跳转固定秒数'),
                                      trailing: _settings.horizontalSeekLimitMode ==
                                              HorizontalSeekLimitMode.fixedSeconds
                                          ? Icon(Icons.check,
                                              color: Theme.of(context).colorScheme.primary)
                                          : null,
                                      onTap: () => Navigator.pop(
                                          ctx, HorizontalSeekLimitMode.fixedSeconds),
                                    ),
                                  ],
                                ),
                              ),
                            );
                            if (chosen != null) {
                              await _update(_settings.copyWith(
                                  horizontalSeekLimitMode: chosen));
                            }
                          },
                        ),
                        const Divider(height: 1),
                        ListTile(
                          leading: const Icon(Icons.timelapse_rounded),
                          title: Text(
                            _settings.horizontalSeekLimitMode ==
                                    HorizontalSeekLimitMode.fixedSeconds
                                ? '单次横滑最大跳转秒数'
                                : '单次横滑最大跳转比例',
                          ),
                          subtitle: Text(
                            _settings.horizontalSeekLimitMode ==
                                    HorizontalSeekLimitMode.fixedSeconds
                                ? '${_settings.horizontalSeekMaxSeconds} 秒'
                                : '视频时长的 ${_settings.horizontalSeekMaxPercent}%',
                          ),
                          trailing: const Icon(Icons.chevron_right),
                          onTap: () async {
                            final isFixed = _settings.horizontalSeekLimitMode ==
                                HorizontalSeekLimitMode.fixedSeconds;
                            final options = isFixed
                                ? const [30, 60, 120, 180, 300, 600]
                                : const [2, 5, 10, 15, 20, 30, 50, 100];
                            final current = isFixed
                                ? _settings.horizontalSeekMaxSeconds
                                : _settings.horizontalSeekMaxPercent;
                            final unit = isFixed ? '秒' : '%';
                            final chosen = await showModalBottomSheet<int>(
                              context: context,
                              builder: (ctx) => SafeArea(
                                child: ListView(
                                  shrinkWrap: true,
                                  children: [
                                    Padding(
                                      padding: const EdgeInsets.all(16),
                                      child: Text(isFixed ? '单次横滑最大跳转秒数' : '单次横滑最大跳转比例'),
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
                            if (chosen != null) {
                              await _update(isFixed
                                  ? _settings.copyWith(horizontalSeekMaxSeconds: chosen)
                                  : _settings.copyWith(horizontalSeekMaxPercent: chosen));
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

