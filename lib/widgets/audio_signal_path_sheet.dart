import 'dart:async';

import 'package:flutter/material.dart';

import '../models/browser_item.dart';
import '../models/playback_settings.dart';
import '../services/audio_loudness_service.dart';
import '../services/media3_audio_service.dart';

/// 音频链路详情弹窗（Signal Path）：
/// 实时展示当前曲目来源、编码/采样率/位深/码率、目标响度/实际应用增益、
/// Gapless/交叉淡化切歌模式以及底层输出引擎状态。
Future<void> showAudioSignalPathSheet(
  BuildContext context, {
  required BrowserItem item,
  required PlaybackSettings settings,
  required Duration duration,
}) async {
  final initialFmt = await Media3AudioService.instance.getAudioFormat();
  if (!context.mounted) return;
  await showModalBottomSheet<void>(
    context: context,
    backgroundColor: const Color(0xFF151822),
    isScrollControlled: true,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
    ),
    builder: (_) => _AudioSignalPathContent(
      item: item,
      settings: settings,
      duration: duration,
      initialFormat: initialFmt,
    ),
  );
}

class _AudioSignalPathContent extends StatefulWidget {
  final BrowserItem item;
  final PlaybackSettings settings;
  final Duration duration;
  final Media3AudioFormat initialFormat;

  const _AudioSignalPathContent({
    required this.item,
    required this.settings,
    required this.duration,
    required this.initialFormat,
  });

  @override
  State<_AudioSignalPathContent> createState() => _AudioSignalPathContentState();
}

class _AudioSignalPathContentState extends State<_AudioSignalPathContent> {
  late Media3AudioFormat _fmt;
  StreamSubscription<Media3AudioFormat>? _fmtSub;

  @override
  void initState() {
    super.initState();
    _fmt = widget.initialFormat;
    _fmtSub = Media3AudioService.instance.audioFormatStream.listen((f) {
      if (mounted) setState(() => _fmt = f);
    });
  }

  @override
  void dispose() {
    _fmtSub?.cancel();
    super.dispose();
  }

  String _formatBytes(int bytes) {
    if (bytes <= 0) return '未知';
    const units = ['B', 'KB', 'MB', 'GB'];
    double v = bytes.toDouble();
    int idx = 0;
    while (v >= 1024 && idx < units.length - 1) {
      v /= 1024;
      idx++;
    }
    return '${v.toStringAsFixed(idx == 0 ? 0 : 1)} ${units[idx]}';
  }

  String _estimateBitrateLabel() {
    if (_fmt.bitrate > 0) return _fmt.bitrateLabel;
    final durSec = widget.duration.inMilliseconds / 1000.0;
    if (durSec > 1 && widget.item.size > 0) {
      final estKbps = (widget.item.size * 8 / durSec / 1000).round();
      return '~$estKbps kbps (估算)';
    }
    return '未知';
  }

  String _sourceLabel() {
    switch (widget.item.sourceType) {
      case MediaSourceType.local:
        return '本地存储';
      case MediaSourceType.smb:
        return 'SMB 局域网';
      case MediaSourceType.webdav:
        return 'WebDAV';
    }
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<AudioLoudnessAppliedInfo?>(
      valueListenable: AudioLoudnessService.instance.lastMedia3Applied,
      builder: (context, applied, _) {
        final effectiveApplied =
            (applied != null && applied.cacheKey == widget.item.cacheKey)
                ? applied
                : null;
        final gainDb = effectiveApplied?.appliedGainDb ?? _fmt.appliedGainDb;
        final isBoost = gainDb > 0.01;
        final isAttenuate = gainDb < -0.01;

        final loudnessColor = !widget.settings.loudnessEnabled
            ? const Color(0xFF7B8499)
            : (effectiveApplied?.source == 'unscanned'
                ? const Color(0xFFF5B041)
                : (isBoost
                    ? const Color(0xFF56CCF2)
                    : const Color(0xFF4CD964)));

        final gainMethod = !widget.settings.loudnessEnabled
            ? '旁通（直通输出）'
            : (effectiveApplied?.source == 'unscanned'
                ? '未命中缓存（0.00 dB 旁通）'
                : (isBoost
                    ? (_fmt.loudnessEnhancerActive
                        ? 'LoudnessEnhancer (+${gainDb.toStringAsFixed(2)} dB)'
                        : 'LoudnessEnhancer 待挂载')
                    : (isAttenuate
                        ? 'ExoPlayer 线性衰减 (${gainDb.toStringAsFixed(2)} dB)'
                        : '无需调整 (0.00 dB)')));

        final transitionMode = widget.settings.audioCrossfadeMs > 0
            ? '交叉淡入淡出 (${(widget.settings.audioCrossfadeMs / 1000).toStringAsFixed(1)}s 等功率)'
            : (widget.settings.audioGaplessEnabled
                ? 'Gapless 无缝队列（原生采样级）'
                : '标准切歌');

        final codecBadgeColor = _fmt.codecLabel == 'FLAC' ||
                _fmt.codecLabel == 'ALAC' ||
                _fmt.codecLabel == 'PCM / WAV' ||
                _fmt.codecLabel == 'DSD'
            ? const Color(0xFF4CD964)
            : const Color(0xFF4F8EF7);

        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 14, 20, 20),
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      const Icon(
                        Icons.graphic_eq_rounded,
                        color: Color(0xFF4F8EF7),
                        size: 20,
                      ),
                      const SizedBox(width: 8),
                      const Text(
                        '音频链路详情',
                        style: TextStyle(
                          color: Colors.white,
                          fontSize: 17,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const Spacer(),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 3,
                        ),
                        decoration: BoxDecoration(
                          color: codecBadgeColor.withValues(alpha: 0.16),
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(
                            color: codecBadgeColor.withValues(alpha: 0.45),
                          ),
                        ),
                        child: Text(
                          '${_fmt.codecLabel} · ${_fmt.sampleRateLabel}',
                          style: TextStyle(
                            color: codecBadgeColor,
                            fontSize: 11,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 14),
                  const Divider(height: 1, color: Colors.white12),
                  const SizedBox(height: 14),
                  _ChainNode(
                    dotColor: const Color(0xFF9EA7BD),
                    title: '音源文件',
                    rows: [
                      ('文件', widget.item.name),
                      ('来源', '${_sourceLabel()} · ${_formatBytes(widget.item.size)}'),
                    ],
                  ),
                  _ChainNode(
                    dotColor: codecBadgeColor,
                    title: '解码与音频格式',
                    rows: [
                      ('编码', _fmt.mimeType.isNotEmpty
                          ? '${_fmt.codecLabel} (${_fmt.mimeType})'
                          : _fmt.codecLabel),
                      ('采样率', _fmt.sampleRateLabel),
                      ('位深', _fmt.bitDepthLabel),
                      ('声道', _fmt.channelLabel),
                      ('码率', _estimateBitrateLabel()),
                    ],
                  ),
                  _ChainNode(
                    dotColor: loudnessColor,
                    title: '响度标准化增益',
                    rows: [
                      ('状态', effectiveApplied?.modeLabel ??
                          (widget.settings.loudnessEnabled ? '已开启' : '已关闭')),
                      ('目标响度', '${widget.settings.loudnessTargetLufs.toStringAsFixed(1)} LUFS'),
                      if (effectiveApplied?.measuredLufs != null)
                        ('实测响度', '${effectiveApplied!.measuredLufs!.toStringAsFixed(1)} LUFS'
                            '${effectiveApplied.source == 'album' ? ' (专辑均值)' : ''}'),
                      if (effectiveApplied?.truePeakDbtp != null)
                        ('真峰值 / LRA', '${effectiveApplied!.truePeakDbtp!.toStringAsFixed(1)} dBTP'
                            ' · ${(effectiveApplied.lra ?? 0).toStringAsFixed(1)} LU'),
                      ('实际应用增益', _fmt.gainLabel +
                          (effectiveApplied?.clippingLimited == true
                              ? '（防削波已限制，原始 ${effectiveApplied!.rawGainDb >= 0 ? '+' : ''}${effectiveApplied.rawGainDb.toStringAsFixed(2)} dB）'
                              : '')),
                      ('增益方式', gainMethod),
                    ],
                  ),
                  _ChainNode(
                    dotColor: const Color(0xFFB388FF),
                    title: '切歌与淡入淡出',
                    rows: [
                      ('切歌模式', transitionMode),
                      ('启停微淡化', widget.settings.audioFadeOnPlayPauseMs > 0
                          ? '${widget.settings.audioFadeOnPlayPauseMs} ms'
                          : '关闭'),
                    ],
                  ),
                  _ChainNode(
                    dotColor: const Color(0xFF4F8EF7),
                    title: '输出引擎',
                    isLast: true,
                    rows: [
                      ('引擎', 'AndroidX Media3 (ExoPlayer)'),
                      ('AudioSession', _fmt.audioSessionId > 0
                          ? '#${_fmt.audioSessionId}'
                          : '未分配'),
                    ],
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

class _ChainNode extends StatelessWidget {
  final Color dotColor;
  final String title;
  final List<(String, String)> rows;
  final bool isLast;

  const _ChainNode({
    required this.dotColor,
    required this.title,
    required this.rows,
    this.isLast = false,
  });

  @override
  Widget build(BuildContext context) {
    return IntrinsicHeight(
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SizedBox(
            width: 24,
            child: Column(
              children: [
                const SizedBox(height: 4),
                Container(
                  width: 10,
                  height: 10,
                  decoration: BoxDecoration(
                    color: dotColor,
                    shape: BoxShape.circle,
                    boxShadow: [
                      BoxShadow(
                        color: dotColor.withValues(alpha: 0.45),
                        blurRadius: 6,
                      ),
                    ],
                  ),
                ),
                if (!isLast)
                  Expanded(
                    child: Container(
                      width: 2,
                      margin: const EdgeInsets.symmetric(vertical: 3),
                      color: Colors.white.withValues(alpha: 0.14),
                    ),
                  ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Padding(
              padding: EdgeInsets.only(bottom: isLast ? 0 : 14),
              child: Container(
                padding: const EdgeInsets.fromLTRB(12, 9, 12, 9),
                decoration: BoxDecoration(
                  color: Colors.white.withValues(alpha: 0.05),
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(
                    color: Colors.white.withValues(alpha: 0.07),
                  ),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      style: TextStyle(
                        color: dotColor,
                        fontSize: 12,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const SizedBox(height: 6),
                    for (final r in rows)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 2),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            SizedBox(
                              width: 82,
                              child: Text(
                                r.$1,
                                style: TextStyle(
                                  color: Colors.white.withValues(alpha: 0.52),
                                  fontSize: 12,
                                ),
                              ),
                            ),
                            Expanded(
                              child: Text(
                                r.$2,
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 12,
                                  fontWeight: FontWeight.w500,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
