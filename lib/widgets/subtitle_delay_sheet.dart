import 'package:flutter/material.dart';

import '../l10n/l10n_ext.dart';

/// 视频字幕时间轴偏移调节弹窗（内置与外挂字幕通用）。
///
/// - 正值（`+`）：字幕延后显示；
/// - 负值（`-`）：字幕提前显示；
/// - 支持微调（±0.1s / ±0.5s）、大范围步进（±1s / ±5s / ±10s）、
///   `-60s ~ +60s` 连续滑块及手动输入任意秒数。
class SubtitleDelaySheet extends StatefulWidget {
  final double initialDelaySec;
  final ValueChanged<double> onChanged;

  const SubtitleDelaySheet({
    super.key,
    required this.initialDelaySec,
    required this.onChanged,
  });

  static Future<void> show(
    BuildContext context, {
    required double initialDelaySec,
    required ValueChanged<double> onChanged,
  }) {
    return showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: false,
      backgroundColor: const Color(0xFF181A24),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
      ),
      builder: (_) => SubtitleDelaySheet(
        initialDelaySec: initialDelaySec,
        onChanged: onChanged,
      ),
    );
  }

  @override
  State<SubtitleDelaySheet> createState() => _SubtitleDelaySheetState();
}

class _SubtitleDelaySheetState extends State<SubtitleDelaySheet> {
  static const double _sliderMin = -60.0;
  static const double _sliderMax = 60.0;

  late double _delaySec;

  @override
  void initState() {
    super.initState();
    _delaySec = widget.initialDelaySec;
  }

  void _apply(double next) {
    final rounded = (next * 10).round() / 10.0;
    setState(() => _delaySec = rounded);
    widget.onChanged(rounded);
  }

  String _formatDelay(double sec) {
    final sign = sec > 0 ? '+' : '';
    return '$sign${sec.toStringAsFixed(1)} s';
  }

  Future<void> _promptManualInput() async {
    final ctrl = TextEditingController(text: _delaySec.toStringAsFixed(1));
    final l = context.l10n;
    final parsed = await showDialog<double>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(l.subtitleDelayManualTitle),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          keyboardType: const TextInputType.numberWithOptions(
            decimal: true,
            signed: true,
          ),
          decoration: InputDecoration(
            hintText: l.subtitleDelayManualHint,
            suffixText: 's',
          ),
          onSubmitted: (v) => Navigator.pop(ctx, double.tryParse(v.trim())),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(l.cancel),
          ),
          FilledButton(
            onPressed: () =>
                Navigator.pop(ctx, double.tryParse(ctrl.text.trim())),
            child: Text(l.ok),
          ),
        ],
      ),
    );
    ctrl.dispose();
    if (parsed != null && parsed.isFinite) {
      _apply(parsed.clamp(-3600.0, 3600.0));
    }
  }

  Widget _stepButton(String label, double delta, {bool accent = false}) {
    return OutlinedButton(
      onPressed: () => _apply(_delaySec + delta),
      style: OutlinedButton.styleFrom(
        foregroundColor: accent ? const Color(0xFF4F8EF7) : Colors.white,
        side: BorderSide(
          color: accent
              ? const Color(0xFF4F8EF7).withValues(alpha: 0.7)
              : Colors.white24,
        ),
        minimumSize: const Size(54, 36),
        padding: const EdgeInsets.symmetric(horizontal: 10),
        visualDensity: VisualDensity.compact,
      ),
      child: Text(label, style: const TextStyle(fontSize: 12.5)),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final sliderVal = _delaySec.clamp(_sliderMin, _sliderMax);

    return SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(18, 10, 18, 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                const Icon(Icons.av_timer_rounded, color: Colors.white70),
                const SizedBox(width: 8),
                Text(
                  l.subtitleDelayTitle,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 16,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const Spacer(),
                TextButton.icon(
                  onPressed: _promptManualInput,
                  icon: const Icon(Icons.edit_outlined, size: 16),
                  label: Text(l.subtitleDelayManualBtn),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              _formatDelay(_delaySec),
              style: const TextStyle(
                color: Color(0xFF4F8EF7),
                fontSize: 28,
                fontWeight: FontWeight.w700,
                fontFeatures: [FontFeature.tabularFigures()],
              ),
            ),
            const SizedBox(height: 2),
            Text(
              l.subtitleDelayTip,
              style: TextStyle(
                color: Colors.white.withValues(alpha: 0.6),
                fontSize: 12,
              ),
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                Text(
                  l.subtitleDelayFineLabel,
                  style: TextStyle(
                    color: Colors.white.withValues(alpha: 0.7),
                    fontSize: 12,
                  ),
                ),
                const Spacer(),
                Wrap(
                  spacing: 6,
                  children: [
                    _stepButton('-0.5s', -0.5),
                    _stepButton('-0.1s', -0.1),
                    FilledButton.tonal(
                      onPressed: () => _apply(0.0),
                      style: FilledButton.styleFrom(
                        minimumSize: const Size(52, 36),
                        padding: const EdgeInsets.symmetric(horizontal: 10),
                        visualDensity: VisualDensity.compact,
                      ),
                      child: Text(
                        l.subtitleDelayReset,
                        style: const TextStyle(fontSize: 12.5),
                      ),
                    ),
                    _stepButton('+0.1s', 0.1),
                    _stepButton('+0.5s', 0.5),
                  ],
                ),
              ],
            ),
            const SizedBox(height: 10),
            Row(
              children: [
                Text(
                  l.subtitleDelayCoarseLabel,
                  style: TextStyle(
                    color: Colors.white.withValues(alpha: 0.7),
                    fontSize: 12,
                  ),
                ),
                const Spacer(),
                Wrap(
                  spacing: 6,
                  children: [
                    _stepButton('-10s', -10, accent: true),
                    _stepButton('-5s', -5, accent: true),
                    _stepButton('-1s', -1, accent: true),
                    _stepButton('+1s', 1, accent: true),
                    _stepButton('+5s', 5, accent: true),
                    _stepButton('+10s', 10, accent: true),
                  ],
                ),
              ],
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                Text(
                  '-60s',
                  style: TextStyle(
                    color: Colors.white.withValues(alpha: 0.55),
                    fontSize: 11.5,
                  ),
                ),
                Expanded(
                  child: Slider(
                    value: sliderVal,
                    min: _sliderMin,
                    max: _sliderMax,
                    divisions: 240,
                    label: _formatDelay(sliderVal),
                    onChanged: (v) {
                      final rounded = (v * 2).round() / 2.0;
                      setState(() => _delaySec = rounded);
                      widget.onChanged(rounded);
                    },
                  ),
                ),
                Text(
                  '+60s',
                  style: TextStyle(
                    color: Colors.white.withValues(alpha: 0.55),
                    fontSize: 11.5,
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
