import 'package:flutter/material.dart';

import '../../models/playback_settings.dart';

class SubtitleSettingsScreen extends StatefulWidget {
  const SubtitleSettingsScreen({super.key});

  @override
  State<SubtitleSettingsScreen> createState() => _SubtitleSettingsScreenState();
}

class _SubtitleSettingsScreenState extends State<SubtitleSettingsScreen> {
  PlaybackSettings _settings = const PlaybackSettings();
  bool _loading = true;
  bool _previewLandscape = true;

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

  Future<void> _resetDefaults() async {
    const def = PlaybackSettings();
    await _update(
      _settings.copyWith(
        subtitleScaleMode: def.subtitleScaleMode,
        subtitleFontSize: def.subtitleFontSize,
        subtitleScaleLandscape: def.subtitleScaleLandscape,
        subtitleScalePortrait: def.subtitleScalePortrait,
        subtitlePos: def.subtitlePos,
        subtitleBold: def.subtitleBold,
        subtitleBorderSize: def.subtitleBorderSize,
        subtitleUseMargins: def.subtitleUseMargins,
      ),
    );
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('已恢复字幕默认设置')),
      );
    }
  }

  String _modeLabel(SubtitleScaleMode mode) {
    switch (mode) {
      case SubtitleScaleMode.video:
        return '按视频画面等比缩放（推荐）';
      case SubtitleScaleMode.fixed:
        return '固定基准大小（720p）';
      case SubtitleScaleMode.window:
        return '按窗口高度缩放（mpv 默认）';
    }
  }

  String _modeDesc(SubtitleScaleMode mode) {
    switch (mode) {
      case SubtitleScaleMode.video:
        return '横屏与竖屏均按实际视频画面高度等比缩放，避免竖屏字幕异常放大。';
      case SubtitleScaleMode.fixed:
        return '以 720p 为固定基准，不随画面或窗口大小变化；横屏下会偏小。';
      case SubtitleScaleMode.window:
        return '随屏幕窗口高度缩放；全面屏竖屏下字幕可能明显偏大。';
    }
  }

  Future<void> _pickScaleMode() async {
    final chosen = await showModalBottomSheet<SubtitleScaleMode>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.all(16),
              child: Text(
                '字幕缩放模式',
                style: Theme.of(context).textTheme.titleMedium,
              ),
            ),
            const Divider(height: 1),
            ...SubtitleScaleMode.values.map(
              (m) => ListTile(
                title: Text(_modeLabel(m)),
                subtitle: Text(_modeDesc(m)),
                trailing: m == _settings.subtitleScaleMode
                    ? const Icon(Icons.check)
                    : null,
                onTap: () => Navigator.pop(ctx, m),
              ),
            ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
    if (chosen != null) {
      await _update(_settings.copyWith(subtitleScaleMode: chosen));
    }
  }

  double _previewEffectiveFontPx() {
    // 16:9 sample video rendered inside landscape vs portrait preview frame
    final double modeFactor;
    switch (_settings.subtitleScaleMode) {
      case SubtitleScaleMode.video:
        modeFactor = _previewLandscape ? 1.0 : 0.62;
        break;
      case SubtitleScaleMode.fixed:
        modeFactor = 0.72;
        break;
      case SubtitleScaleMode.window:
        modeFactor = _previewLandscape ? 1.0 : 1.75;
        break;
    }
    final userScale = _previewLandscape
        ? _settings.subtitleScaleLandscape
        : _settings.subtitleScalePortrait;
    return (_settings.subtitleFontSize * 0.42 * modeFactor * userScale)
        .clamp(8.0, 42.0);
  }

  Widget _buildPreviewCard(ColorScheme cs) {
    final fontPx = _previewEffectiveFontPx();
    final borderPx = (_settings.subtitleBorderSize * 0.85).clamp(0.0, 4.5);
    final bottomFrac = ((100 - _settings.subtitlePos) / 100.0).clamp(0.0, 0.5);
    final textStyle = TextStyle(
      fontSize: fontPx,
      fontWeight: _settings.subtitleBold ? FontWeight.w700 : FontWeight.w500,
      height: 1.25,
    );

    return Card(
      margin: const EdgeInsets.only(bottom: 12),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 12, 8),
            child: Row(
              children: [
                Text(
                  '效果预览',
                  style: Theme.of(context).textTheme.titleSmall?.copyWith(
                        color: cs.primary,
                      ),
                ),
                const Spacer(),
                SegmentedButton<bool>(
                  segments: const [
                    ButtonSegment<bool>(
                      value: true,
                      label: Text('横屏'),
                      icon: Icon(Icons.stay_current_landscape, size: 16),
                    ),
                    ButtonSegment<bool>(
                      value: false,
                      label: Text('竖屏'),
                      icon: Icon(Icons.stay_current_portrait, size: 16),
                    ),
                  ],
                  selected: {_previewLandscape},
                  onSelectionChanged: (s) {
                    setState(() => _previewLandscape = s.first);
                  },
                  showSelectedIcon: false,
                  style: const ButtonStyle(
                    visualDensity: VisualDensity.compact,
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                ),
              ],
            ),
          ),
          Container(
            height: 168,
            margin: const EdgeInsets.fromLTRB(16, 0, 16, 14),
            decoration: BoxDecoration(
              color: const Color(0xFF101318),
              borderRadius: BorderRadius.circular(10),
            ),
            child: Center(
              child: AspectRatio(
                aspectRatio: _previewLandscape ? 19.5 / 9 : 9 / 16,
                child: Container(
                  decoration: BoxDecoration(
                    color: Colors.black,
                    borderRadius: BorderRadius.circular(6),
                    border: Border.all(
                      color: Colors.white.withValues(alpha: 0.14),
                    ),
                  ),
                  child: Stack(
                    children: [
                      Center(
                        child: AspectRatio(
                          aspectRatio: 16 / 9,
                          child: Container(
                            decoration: const BoxDecoration(
                              gradient: LinearGradient(
                                begin: Alignment.topLeft,
                                end: Alignment.bottomRight,
                                colors: [
                                  Color(0xFF283447),
                                  Color(0xFF18202B),
                                ],
                              ),
                            ),
                            child: _settings.subtitleUseMargins
                                ? null
                                : _buildPreviewSubtitle(
                                    textStyle,
                                    borderPx,
                                    bottomFrac,
                                  ),
                          ),
                        ),
                      ),
                      if (_settings.subtitleUseMargins)
                        Positioned.fill(
                          child: _buildPreviewSubtitle(
                            textStyle,
                            borderPx,
                            bottomFrac,
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildPreviewSubtitle(
    TextStyle textStyle,
    double borderPx,
    double bottomFrac,
  ) {
    const sample = '这是一段字幕效果预览';
    return LayoutBuilder(
      builder: (ctx, c) => Align(
        alignment: Alignment(0, 1.0 - bottomFrac * 2.0),
        child: Padding(
          padding: EdgeInsets.only(
            left: 8,
            right: 8,
            bottom: (c.maxHeight * 0.06).clamp(2.0, 10.0),
          ),
          child: Stack(
            children: [
              if (borderPx > 0.05)
                Text(
                  sample,
                  textAlign: TextAlign.center,
                  style: textStyle.copyWith(
                    foreground: Paint()
                      ..style = PaintingStyle.stroke
                      ..strokeWidth = borderPx * 1.4
                      ..color = Colors.black,
                  ),
                ),
              Text(
                sample,
                textAlign: TextAlign.center,
                style: textStyle.copyWith(color: Colors.white),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildSliderTile({
    required IconData icon,
    required String title,
    required String valueLabel,
    String? subtitle,
    required double value,
    required double min,
    required double max,
    required int divisions,
    required ValueChanged<double> onChanged,
    required ValueChanged<double> onChangeEnd,
  }) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(icon, size: 22),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(title, style: Theme.of(context).textTheme.bodyLarge),
                    if (subtitle != null)
                      Text(
                        subtitle,
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
                              color: Theme.of(context)
                                  .colorScheme
                                  .onSurfaceVariant,
                            ),
                      ),
                  ],
                ),
              ),
              Text(
                valueLabel,
                style: Theme.of(context).textTheme.labelLarge?.copyWith(
                      color: Theme.of(context).colorScheme.primary,
                    ),
              ),
            ],
          ),
          Slider(
            value: value.clamp(min, max),
            min: min,
            max: max,
            divisions: divisions,
            onChanged: onChanged,
            onChangeEnd: onChangeEnd,
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(
        title: const Text('字幕设置'),
        actions: [
          IconButton(
            tooltip: '恢复默认',
            onPressed: _loading ? null : _resetDefaults,
            icon: const Icon(Icons.restart_alt_rounded),
          ),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: const EdgeInsets.all(16),
              children: [
                _buildPreviewCard(cs),
                Card(
                  clipBehavior: Clip.antiAlias,
                  child: Column(
                    children: [
                      ListTile(
                        leading: const Icon(Icons.aspect_ratio_rounded),
                        title: const Text('字幕缩放模式'),
                        subtitle: Text(_modeLabel(_settings.subtitleScaleMode)),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: _pickScaleMode,
                      ),
                      const Divider(height: 1),
                      _buildSliderTile(
                        icon: Icons.format_size_rounded,
                        title: '基础字号',
                        subtitle: '主要影响 SRT / VTT 等纯文本字幕（不破坏 ASS 特效排版）',
                        valueLabel: '${_settings.subtitleFontSize.round()}',
                        value: _settings.subtitleFontSize,
                        min: 20,
                        max: 72,
                        divisions: 52,
                        onChanged: (v) => setState(
                          () => _settings = _settings.copyWith(
                            subtitleFontSize: v.roundToDouble(),
                          ),
                        ),
                        onChangeEnd: (v) => _update(
                          _settings.copyWith(
                            subtitleFontSize: v.roundToDouble(),
                          ),
                        ),
                      ),
                      const Divider(height: 1),
                      _buildSliderTile(
                        icon: Icons.stay_current_landscape,
                        title: '横屏字幕倍率',
                        subtitle: '对 SRT 与 ASS 字幕同时生效',
                        valueLabel:
                            '${_settings.subtitleScaleLandscape.toStringAsFixed(2)}x',
                        value: _settings.subtitleScaleLandscape,
                        min: 0.5,
                        max: 2.0,
                        divisions: 30,
                        onChanged: (v) => setState(
                          () => _settings = _settings.copyWith(
                            subtitleScaleLandscape:
                                (v * 20).round() / 20.0,
                          ),
                        ),
                        onChangeEnd: (v) => _update(
                          _settings.copyWith(
                            subtitleScaleLandscape:
                                (v * 20).round() / 20.0,
                          ),
                        ),
                      ),
                      const Divider(height: 1),
                      _buildSliderTile(
                        icon: Icons.stay_current_portrait,
                        title: '竖屏字幕倍率',
                        subtitle: '竖屏播放时自动切换为该倍率',
                        valueLabel:
                            '${_settings.subtitleScalePortrait.toStringAsFixed(2)}x',
                        value: _settings.subtitleScalePortrait,
                        min: 0.5,
                        max: 2.0,
                        divisions: 30,
                        onChanged: (v) => setState(
                          () => _settings = _settings.copyWith(
                            subtitleScalePortrait:
                                (v * 20).round() / 20.0,
                          ),
                        ),
                        onChangeEnd: (v) => _update(
                          _settings.copyWith(
                            subtitleScalePortrait:
                                (v * 20).round() / 20.0,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 12),
                Card(
                  clipBehavior: Clip.antiAlias,
                  child: Column(
                    children: [
                      _buildSliderTile(
                        icon: Icons.vertical_align_bottom_rounded,
                        title: '垂直位置',
                        subtitle: '100% 为最底部，数值越小字幕越靠上',
                        valueLabel: '${_settings.subtitlePos}%',
                        value: _settings.subtitlePos.toDouble(),
                        min: 50,
                        max: 100,
                        divisions: 50,
                        onChanged: (v) => setState(
                          () => _settings = _settings.copyWith(
                            subtitlePos: v.round(),
                          ),
                        ),
                        onChangeEnd: (v) => _update(
                          _settings.copyWith(subtitlePos: v.round()),
                        ),
                      ),
                      const Divider(height: 1),
                      SwitchListTile(
                        secondary: const Icon(Icons.crop_free_rounded),
                        title: const Text('允许显示在黑边内'),
                        subtitle: const Text('关闭时纯文本字幕严格限制在视频画面内部'),
                        value: _settings.subtitleUseMargins,
                        onChanged: (v) => _update(
                          _settings.copyWith(subtitleUseMargins: v),
                        ),
                      ),
                      const Divider(height: 1),
                      SwitchListTile(
                        secondary: const Icon(Icons.format_bold_rounded),
                        title: const Text('粗体显示'),
                        value: _settings.subtitleBold,
                        onChanged: (v) => _update(
                          _settings.copyWith(subtitleBold: v),
                        ),
                      ),
                      const Divider(height: 1),
                      _buildSliderTile(
                        icon: Icons.border_style_rounded,
                        title: '描边粗细',
                        valueLabel:
                            _settings.subtitleBorderSize.toStringAsFixed(1),
                        value: _settings.subtitleBorderSize,
                        min: 0.0,
                        max: 5.0,
                        divisions: 50,
                        onChanged: (v) => setState(
                          () => _settings = _settings.copyWith(
                            subtitleBorderSize: (v * 10).round() / 10.0,
                          ),
                        ),
                        onChangeEnd: (v) => _update(
                          _settings.copyWith(
                            subtitleBorderSize: (v * 10).round() / 10.0,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 12),
                Text(
                  '提示：修改会在下次打开视频或横竖屏切换时生效；「横屏/竖屏倍率」可在保持视频等比缩放的前提下微调个人观看手感。',
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: cs.onSurfaceVariant,
                      ),
                ),
              ],
            ),
    );
  }
}
