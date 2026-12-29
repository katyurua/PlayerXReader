import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:media_kit/media_kit.dart';

/// 单行统计条目（标签 + 数值 + 可选高亮颜色）。
class _StatRow {
  final String label;
  final String value;
  final Color? valueColor;

  const _StatRow(this.label, this.value, {this.valueColor});
}

/// 统计分组。
class _StatSection {
  final String title;
  final Color accent;
  final List<_StatRow> rows;

  const _StatSection({
    required this.title,
    required this.accent,
    required this.rows,
  });
}

/// PC 版 mpv `stats.lua` 风格的播放器全量统计快照。
class PlayerStatsSnapshot {
  final String titleLine;
  final String hwBadge;
  final bool isHwActive;
  final String speedBadge;
  final bool isFrameSkipActive;
  final String engineBadge;

  final List<_StatSection> fileSections;
  final List<_StatSection> videoSections;
  final List<_StatSection> colorVoSections;
  final List<_StatSection> syncSections;
  final List<_StatSection> dropSections;
  final List<_StatSection> cacheSections;
  final List<_StatSection> audioSections;
  final List<_StatSection> subSections;

  const PlayerStatsSnapshot({
    required this.titleLine,
    required this.hwBadge,
    required this.isHwActive,
    required this.speedBadge,
    required this.isFrameSkipActive,
    required this.engineBadge,
    required this.fileSections,
    required this.videoSections,
    required this.colorVoSections,
    required this.syncSections,
    required this.dropSections,
    required this.cacheSections,
    required this.audioSections,
    required this.subSections,
  });

  /// 供非 media_kit 核心（原生 mpv-android JNI / fvp libmdk）快速构造统一统计快照。
  factory PlayerStatsSnapshot.simple({
    required String titleLine,
    required String engineBadge,
    required String hwBadge,
    required bool isHwActive,
    required String speedBadge,
    required bool isFrameSkipActive,
    required String fileSummary,
    required String videoSummary,
    required String syncSummary,
    required String dropSummary,
    required String cacheSummary,
    required String audioSummary,
    required String voSummary,
  }) {
    return PlayerStatsSnapshot(
      titleLine: titleLine,
      engineBadge: engineBadge,
      hwBadge: hwBadge,
      isHwActive: isHwActive,
      speedBadge: speedBadge,
      isFrameSkipActive: isFrameSkipActive,
      fileSections: [
        _StatSection(
          title: 'FILE / MEDIA',
          accent: const Color(0xFF56CCF2),
          rows: [_StatRow('摘要', fileSummary)],
        ),
      ],
      videoSections: [
        _StatSection(
          title: 'VIDEO / DECODER',
          accent: const Color(0xFF7CE38B),
          rows: [_StatRow('摘要', videoSummary)],
        ),
      ],
      colorVoSections: [
        _StatSection(
          title: 'COLOR / VO',
          accent: const Color(0xFF9B8CFF),
          rows: [_StatRow('渲染', voSummary)],
        ),
      ],
      syncSections: [
        _StatSection(
          title: 'SPEED & A/V SYNC',
          accent: const Color(0xFFFFC857),
          rows: [_StatRow('同步', syncSummary)],
        ),
      ],
      dropSections: [
        _StatSection(
          title: 'DROPPED FRAMES',
          accent: const Color(0xFFFF6B6B),
          rows: [_StatRow('丢帧', dropSummary)],
        ),
      ],
      cacheSections: [
        _StatSection(
          title: 'CACHE / DEMUXER',
          accent: const Color(0xFF4F8EF7),
          rows: [_StatRow('缓冲', cacheSummary)],
        ),
      ],
      audioSections: [
        _StatSection(
          title: 'AUDIO',
          accent: const Color(0xFF64DFDF),
          rows: [_StatRow('摘要', audioSummary)],
        ),
      ],
      subSections: const [],
    );
  }
}

/// 并发采集 mpv 运行时统计属性，构建 [PlayerStatsSnapshot]。
///
/// 采用 `Future.wait` 批量并发读取以降低平台通道往返延迟，避免串行阻塞。
Future<PlayerStatsSnapshot> collectPlayerStats({
  required Player player,
  required String fallbackFileName,
  required double uiSpeed,
  required Duration position,
  required Duration duration,
  required bool useHardwareDecode,
  required String Function(Duration) formatDuration,
  String engineBadge = 'media_kit',
}) async {
  final st = player.state;
  final Map<String, String> p = {};

  if (player.platform is NativePlayer) {
    final np = player.platform as NativePlayer;
    const keys = <String>[
      // File & container
      'filename',
      'media-title',
      'file-format',
      'file-size',
      'chapter',
      'chapters',
      'vid',
      'aid',
      'sid',
      // Playback / speed / sync
      'speed',
      'video-speed-correction',
      'audio-speed-correction',
      'avsync',
      'total-avsync-change',
      'vsync-ratio',
      // Cache & demuxer
      'demuxer-cache-duration',
      'demuxer-cache-time',
      'cache-speed',
      'demuxer-max-bytes',
      'demuxer-via-network',
      'paused-for-cache',
      'cache-buffering-state',
      'demuxer-cache-idle',
      // Video & decoder
      'video-codec',
      'video-format',
      'hwdec',
      'hwdec-current',
      'video-params/w',
      'video-params/h',
      'video-params/dw',
      'video-params/dh',
      'video-params/aspect',
      'video-params/pixelformat',
      'video-params/hw-pixelformat',
      'video-params/colorlevels',
      'video-params/colormatrix',
      'video-params/primaries',
      'video-params/gamma',
      'video-params/rotate',
      'video-bitrate',
      'container-fps',
      'estimated-vf-fps',
      'display-fps',
      'estimated-display-fps',
      'vd-lavc-skipframe',
      'framedrop',
      'frame-drop-count',
      'decoder-frame-drop-count',
      'mistimed-frame-count',
      'vo-delayed-frame-count',
      'estimated-frame-number',
      'estimated-frame-count',
      'current-vo',
      'vf',
      // Audio
      'audio-codec',
      'audio-codec-name',
      'audio-bitrate',
      'audio-params/samplerate',
      'audio-params/channels',
      'audio-params/channel-count',
      'audio-params/format',
      'audio-out-params/samplerate',
      'audio-out-params/channels',
      'audio-out-params/format',
      'current-ao',
      'audio-buffer',
      'audio-delay',
      'af',
      // Subtitle
      'sub-delay',
      'sub-speed',
      'current-tracks/sub/codec',
      'current-tracks/sub/lang',
    ];

    final entries = await Future.wait(
      keys.map((k) async {
        try {
          final v = await np.getProperty(k);
          return MapEntry(k, v.trim());
        } catch (_) {
          return MapEntry(k, '');
        }
      }),
    );
    for (final e in entries) {
      p[e.key] = e.value;
    }
  }

  String val(String key) {
    final v = p[key];
    return (v == null || v.isEmpty) ? '' : v;
  }

  String orDash(String s) => s.isEmpty ? '-' : s;

  String fmtBytes(String raw) {
    final b = double.tryParse(raw);
    if (b == null || b <= 0) return '-';
    if (b >= 1024 * 1024 * 1024) {
      return '${(b / (1024 * 1024 * 1024)).toStringAsFixed(2)} GiB';
    }
    if (b >= 1024 * 1024) {
      return '${(b / (1024 * 1024)).toStringAsFixed(1)} MiB';
    }
    if (b >= 1024) {
      return '${(b / 1024).toStringAsFixed(1)} KiB';
    }
    return '${b.round()} B';
  }

  String fmtSpeedBytes(String raw) {
    final b = double.tryParse(raw);
    if (b == null || b <= 0) return '-';
    if (b >= 1024 * 1024) {
      return '${(b / (1024 * 1024)).toStringAsFixed(2)} MB/s';
    }
    if (b >= 1024) {
      return '${(b / 1024).toStringAsFixed(1)} KB/s';
    }
    return '${b.round()} B/s';
  }

  String fmtBitrate(String raw) {
    final bps = double.tryParse(raw);
    if (bps == null || bps <= 0) return '-';
    if (bps >= 1000 * 1000) {
      return '${(bps / (1000 * 1000)).toStringAsFixed(2)} Mbps';
    }
    return '${(bps / 1000).round()} kbps';
  }

  String fmtNum(String raw, {int digits = 2, String suffix = ''}) {
    final n = double.tryParse(raw);
    if (n == null) return '-';
    return '${n.toStringAsFixed(digits)}$suffix';
  }

  String fmtPositiveNum(String raw, {int digits = 2, String suffix = ''}) {
    final n = double.tryParse(raw);
    if (n == null || n <= 0) return '-';
    return '${n.toStringAsFixed(digits)}$suffix';
  }

  String fmtMsFromSec(String raw, {int digits = 1}) {
    final s = double.tryParse(raw);
    if (s == null) return '-';
    final ms = s * 1000.0;
    final sign = ms > 0 ? '+' : '';
    return '$sign${ms.toStringAsFixed(digits)} ms';
  }

  String fmtInt(String raw) {
    final n = int.tryParse(raw);
    if (n != null) return '$n';
    final d = double.tryParse(raw);
    if (d != null) return '${d.round()}';
    return '-';
  }

  // Title / File
  final fileName = val('filename').isNotEmpty ? val('filename') : fallbackFileName;
  final mediaTitle = val('media-title');
  final fileFormat = val('file-format');
  final fileSize = fmtBytes(val('file-size'));
  final chapterIdx = int.tryParse(val('chapter'));
  final chapterCnt = int.tryParse(val('chapters'));
  final chapterStr = (chapterIdx != null && chapterCnt != null && chapterCnt > 0)
      ? '${chapterIdx + 1} / $chapterCnt'
      : '-';
  final tracksStr =
      'V:${orDash(val('vid'))}  A:${orDash(val('aid'))}  S:${orDash(val('sid'))}';

  // Speed & HW badge
  final actualSpeedNum = double.tryParse(val('speed')) ?? uiSpeed;
  final speedStr = actualSpeedNum == actualSpeedNum.roundToDouble()
      ? '${actualSpeedNum.toInt()}x'
      : '${actualSpeedNum.toStringAsFixed(2)}x';
  final skipFrameVal = orDash(val('vd-lavc-skipframe'));
  final frameDropMode = orDash(val('framedrop'));
  final isFrameSkipActive =
      uiSpeed >= 2.5 || (skipFrameVal != '-' && skipFrameVal != 'default');

  final hwCurrentRaw = val('hwdec-current');
  final hwActive = hwCurrentRaw.isNotEmpty && hwCurrentRaw != 'no';
  final hwBadge = hwActive
      ? 'HW: $hwCurrentRaw'
      : (useHardwareDecode ? 'SW (回退)' : 'SW');

  // Resolution / Aspect
  final encW = val('video-params/w').isNotEmpty
      ? val('video-params/w')
      : (st.width?.toString() ?? '');
  final encH = val('video-params/h').isNotEmpty
      ? val('video-params/h')
      : (st.height?.toString() ?? '');
  final encRes = (encW.isNotEmpty && encH.isNotEmpty) ? '${encW}x$encH' : '-';
  final dispW = val('video-params/dw');
  final dispH = val('video-params/dh');
  final aspect = fmtPositiveNum(val('video-params/aspect'), digits: 2);
  final resLine = (dispW.isNotEmpty &&
          dispH.isNotEmpty &&
          (dispW != encW || dispH != encH))
      ? '$encRes → ${dispW}x$dispH ($aspect)'
      : (aspect != '-' ? '$encRes ($aspect)' : encRes);

  // Pixel & Color
  final pixFmt = orDash(val('video-params/pixelformat'));
  final hwPixFmt = val('video-params/hw-pixelformat');
  final pixLine = (hwPixFmt.isNotEmpty && hwPixFmt != pixFmt)
      ? '$pixFmt (hw: $hwPixFmt)'
      : pixFmt;
  final primaries = val('video-params/primaries');
  final gamma = val('video-params/gamma');
  final colormatrix = val('video-params/colormatrix');
  final colorlevels = val('video-params/colorlevels');
  final colorLineParts = <String>[
    if (primaries.isNotEmpty) primaries,
    if (gamma.isNotEmpty) gamma,
    if (colormatrix.isNotEmpty) colormatrix,
    if (colorlevels.isNotEmpty) colorlevels,
  ];
  final colorLine = colorLineParts.isEmpty ? '-' : colorLineParts.join(' / ');
  final rotateVal = int.tryParse(val('video-params/rotate')) ?? 0;

  // Drops color warning
  final dropVoNum = int.tryParse(val('frame-drop-count')) ?? 0;
  final dropDecNum = int.tryParse(val('decoder-frame-drop-count')) ?? 0;
  final mistimedNum = int.tryParse(val('mistimed-frame-count')) ?? 0;
  final delayedNum = int.tryParse(val('vo-delayed-frame-count')) ?? 0;

  Color dropColor(int n) {
    if (n >= 30) return const Color(0xFFFF6B6B);
    if (n > 0) return const Color(0xFFFFC857);
    return Colors.white;
  }

  // FPS
  final cFps = fmtPositiveNum(val('container-fps'), digits: 3);
  final vfFps = fmtPositiveNum(val('estimated-vf-fps'), digits: 2);
  final dispFpsRaw = val('estimated-display-fps').isNotEmpty
      ? val('estimated-display-fps')
      : val('display-fps');
  final dispFps = fmtPositiveNum(dispFpsRaw, digits: 2);
  final frameNum = val('estimated-frame-number');
  final frameCnt = val('estimated-frame-count');
  final frameProgress = (frameNum.isNotEmpty && frameCnt.isNotEmpty)
      ? '$frameNum / $frameCnt'
      : '-';

  // Video Codec
  final vCodec = orDash(
    val('video-codec').isNotEmpty ? val('video-codec') : val('video-format'),
  );
  final hwCfg = orDash(val('hwdec'));
  final vfStr = orDash(val('vf'));

  // Sync
  final avSyncRaw = double.tryParse(val('avsync'));
  final avSyncColor = avSyncRaw == null
      ? Colors.white
      : (avSyncRaw.abs() >= 0.05
          ? const Color(0xFFFF6B6B)
          : (avSyncRaw.abs() >= 0.02
              ? const Color(0xFFFFC857)
              : const Color(0xFF7CE38B)));
  final vSpeedCorr = fmtNum(val('video-speed-correction'), digits: 4);
  final aSpeedCorr = fmtNum(val('audio-speed-correction'), digits: 4);
  final vsyncRatio = fmtPositiveNum(val('vsync-ratio'), digits: 3);

  // Cache
  final cacheDurRaw = double.tryParse(val('demuxer-cache-duration'));
  final cacheDurStr = (cacheDurRaw != null && cacheDurRaw >= 0)
      ? '${cacheDurRaw.toStringAsFixed(1)} s'
      : '-';
  final cacheDurColor = (cacheDurRaw != null && cacheDurRaw < 1.5)
      ? const Color(0xFFFF6B6B)
      : (cacheDurRaw != null && cacheDurRaw < 4.0
          ? const Color(0xFFFFC857)
          : Colors.white);
  final cacheTime = fmtPositiveNum(val('demuxer-cache-time'), digits: 1, suffix: ' s');
  final cacheSpeed = fmtSpeedBytes(val('cache-speed'));
  final maxBytes = fmtBytes(val('demuxer-max-bytes'));
  final viaNetwork = val('demuxer-via-network');
  final pausedCache = val('paused-for-cache');
  final bufPct = val('cache-buffering-state');
  final cacheStateStr = pausedCache == 'yes'
      ? '缓冲暂停${bufPct.isNotEmpty ? " ($bufPct%)" : ""}'
      : (val('demuxer-cache-idle') == 'yes' ? '空闲' : '读取中');

  // Audio
  final aCodec = orDash(
    val('audio-codec').isNotEmpty ? val('audio-codec') : val('audio-codec-name'),
  );
  final aBitrate = fmtBitrate(val('audio-bitrate'));
  final aSrcRate = val('audio-params/samplerate');
  final aSrcCh = val('audio-params/channels');
  final aSrcChCnt = val('audio-params/channel-count');
  final aSrcFmt = val('audio-params/format');
  final aSrcLine = [
    if (aSrcRate.isNotEmpty) '$aSrcRate Hz',
    if (aSrcCh.isNotEmpty)
      (aSrcChCnt.isNotEmpty ? '$aSrcCh (${aSrcChCnt}ch)' : aSrcCh),
    if (aSrcFmt.isNotEmpty) aSrcFmt,
  ].join(' · ');

  final aOutRate = val('audio-out-params/samplerate');
  final aOutCh = val('audio-out-params/channels');
  final aOutFmt = val('audio-out-params/format');
  final aOutLine = [
    if (aOutRate.isNotEmpty) '$aOutRate Hz',
    if (aOutCh.isNotEmpty) aOutCh,
    if (aOutFmt.isNotEmpty) aOutFmt,
  ].join(' · ');
  final aBuf = fmtPositiveNum(val('audio-buffer'), digits: 2, suffix: ' s');
  final aDelay = fmtMsFromSec(val('audio-delay'), digits: 1);
  final ao = orDash(val('current-ao'));
  final af = orDash(val('af'));

  // Subtitle
  final subCodec = val('current-tracks/sub/codec');
  final subLang = val('current-tracks/sub/lang');
  final subInfo = (subCodec.isEmpty && subLang.isEmpty)
      ? (val('sid').isEmpty || val('sid') == 'no' ? '关闭' : '#${val('sid')}')
      : [if (subLang.isNotEmpty) subLang, if (subCodec.isNotEmpty) subCodec]
          .join(' · ');
  final subDelay = fmtMsFromSec(val('sub-delay'), digits: 1);
  final subSpeed = fmtPositiveNum(val('sub-speed'), digits: 2, suffix: 'x');

  return PlayerStatsSnapshot(
    titleLine: fileName,
    hwBadge: hwBadge,
    isHwActive: hwActive,
    speedBadge: isFrameSkipActive ? '$speedStr (跳帧)' : speedStr,
    isFrameSkipActive: isFrameSkipActive,
    engineBadge: engineBadge,
    fileSections: [
      _StatSection(
        title: 'FILE / MEDIA',
        accent: const Color(0xFF56CCF2),
        rows: [
          _StatRow('容器 / 大小', '${orDash(fileFormat)}  ·  $fileSize'),
          if (mediaTitle.isNotEmpty && mediaTitle != fileName)
            _StatRow('标题', mediaTitle),
          _StatRow(
            '进度 / 章节',
            '${formatDuration(position)} / ${formatDuration(duration)}  ·  Ch $chapterStr',
          ),
          _StatRow('轨道', tracksStr),
        ],
      ),
    ],
    videoSections: [
      _StatSection(
        title: 'VIDEO / DECODER',
        accent: const Color(0xFF7CE38B),
        rows: [
          _StatRow('编码', vCodec),
          _StatRow(
            '硬解',
            '$hwBadge  (策略: $hwCfg)',
            valueColor: hwActive
                ? const Color(0xFF7CE38B)
                : const Color(0xFFFFC857),
          ),
          _StatRow('分辨率', resLine),
          _StatRow('码率', fmtBitrate(val('video-bitrate'))),
          _StatRow('像素格式', pixLine),
          _StatRow('帧率', '源 $cFps  →  输出 $vfFps  (屏 $dispFps)'),
          if (frameProgress != '-') _StatRow('帧序号', frameProgress),
        ],
      ),
    ],
    colorVoSections: [
      _StatSection(
        title: 'COLOR / VO',
        accent: const Color(0xFF9B8CFF),
        rows: [
          _StatRow('色彩空间', colorLine),
          if (rotateVal != 0) _StatRow('旋转', '$rotateVal°'),
          _StatRow('VO 驱动', orDash(val('current-vo'))),
          if (vfStr != '-') _StatRow('视频滤镜', vfStr),
        ],
      ),
    ],
    syncSections: [
      _StatSection(
        title: 'SPEED & A/V SYNC',
        accent: const Color(0xFFFFC857),
        rows: [
          _StatRow(
            '倍速',
            '$speedStr (目标 ${uiSpeed.toStringAsFixed(2)}x)',
            valueColor: isFrameSkipActive ? const Color(0xFFFFC857) : null,
          ),
          _StatRow(
            '跳帧策略',
            'skip: $skipFrameVal  ·  drop: $frameDropMode',
            valueColor: isFrameSkipActive ? const Color(0xFFFFC857) : null,
          ),
          _StatRow(
            'A/V 同步',
            fmtMsFromSec(val('avsync'), digits: 2),
            valueColor: avSyncColor,
          ),
          _StatRow('累计修正', fmtMsFromSec(val('total-avsync-change'), digits: 2)),
          _StatRow('速度校正', 'V $vSpeedCorr  ·  A $aSpeedCorr'),
          if (vsyncRatio != '-') _StatRow('VSync 比值', vsyncRatio),
        ],
      ),
    ],
    dropSections: [
      _StatSection(
        title: 'DROPPED FRAMES',
        accent: const Color(0xFFFF6B6B),
        rows: [
          _StatRow(
            'VO / 解码器',
            '${fmtInt(val('frame-drop-count'))}  /  ${fmtInt(val('decoder-frame-drop-count'))}',
            valueColor: dropColor(math.max(dropVoNum, dropDecNum)),
          ),
          _StatRow(
            '错时 / 延迟',
            '${fmtInt(val('mistimed-frame-count'))}  /  ${fmtInt(val('vo-delayed-frame-count'))}',
            valueColor: dropColor(math.max(mistimedNum, delayedNum)),
          ),
        ],
      ),
    ],
    cacheSections: [
      _StatSection(
        title: 'CACHE / DEMUXER',
        accent: const Color(0xFF4F8EF7),
        rows: [
          _StatRow(
            '缓冲时长',
            '$cacheDurStr  (时间轴 $cacheTime)',
            valueColor: cacheDurColor,
          ),
          _StatRow('读取吞吐', '$cacheSpeed  ·  $cacheStateStr'),
          _StatRow(
            '缓存进度',
            '${formatDuration(st.buffer)}  (上限 $maxBytes)',
          ),
          _StatRow(
            '网络流',
            viaNetwork == 'yes' ? '是 (SMB/WebDAV/HTTP)' : (viaNetwork == 'no' ? '否 (本地)' : '-'),
          ),
        ],
      ),
    ],
    audioSections: [
      _StatSection(
        title: 'AUDIO',
        accent: const Color(0xFF64DFDF),
        rows: [
          _StatRow('编码 / 码率', '$aCodec  ·  $aBitrate'),
          _StatRow('源格式', orDash(aSrcLine)),
          _StatRow('输出格式', orDash(aOutLine)),
          _StatRow('AO / 缓冲', '$ao  ·  $aBuf  ·  延迟 $aDelay'),
          if (af != '-') _StatRow('音频滤镜', af),
        ],
      ),
    ],
    subSections: [
      _StatSection(
        title: 'SUBTITLE',
        accent: const Color(0xFFB8C1EC),
        rows: [
          _StatRow('轨道', subInfo),
          _StatRow('延迟 / 速率', '$subDelay  ·  $subSpeed'),
        ],
      ),
    ],
  );
}

/// 仿 PC 版 mpv `stats.lua` 的自适应横/竖屏统计浮层。
///
/// - 横屏：双列布局，尽量在单屏内铺满展示所有核心指标，避免纵向滚动遮挡画面中央。
/// - 竖屏：单列分区紧凑排版，窄屏下保持键值清晰对齐，超出可视高度时平滑滚动。
class PlayerStatsOverlay extends StatelessWidget {
  final PlayerStatsSnapshot snapshot;
  final VoidCallback onClose;

  const PlayerStatsOverlay({
    super.key,
    required this.snapshot,
    required this.onClose,
  });

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    final isLandscape = size.width > size.height;
    final padding = MediaQuery.paddingOf(context);

    final horizontalMargin = isLandscape ? math.max(12.0, padding.left + 8.0) : 10.0;
    final rightMargin = isLandscape ? math.max(12.0, padding.right + 8.0) : 10.0;
    final topOffset = isLandscape ? 48.0 : math.max(54.0, padding.top + 44.0);
    final maxWidth = isLandscape
        ? math.min(size.width - horizontalMargin - rightMargin, 940.0)
        : size.width - horizontalMargin - rightMargin;
    final maxHeight = isLandscape
        ? math.max(160.0, size.height - topOffset - 72.0)
        : math.max(180.0, size.height * 0.68);

    final fontSize = isLandscape
        ? (size.width >= 760 ? 10.2 : 9.3)
        : (size.width >= 400 ? 10.2 : 9.4);
    final labelWidth = isLandscape ? 64.0 : 66.0;

    return Positioned(
      left: horizontalMargin,
      top: topOffset,
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxWidth: maxWidth,
          maxHeight: maxHeight,
        ),
        child: Material(
          color: Colors.transparent,
          child: Container(
            padding: EdgeInsets.symmetric(
              horizontal: isLandscape ? 10 : 9,
              vertical: isLandscape ? 7 : 8,
            ),
            decoration: BoxDecoration(
              color: const Color(0xFF0A0E16).withValues(alpha: 0.80),
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: Colors.white.withValues(alpha: 0.16)),
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withValues(alpha: 0.45),
                  blurRadius: 12,
                  offset: const Offset(0, 4),
                ),
              ],
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _buildHeader(fontSize),
                const SizedBox(height: 5),
                Flexible(
                  child: SingleChildScrollView(
                    physics: const ClampingScrollPhysics(),
                    child: isLandscape
                        ? _buildLandscapeBody(fontSize, labelWidth)
                        : _buildPortraitBody(fontSize, labelWidth),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildHeader(double fontSize) {
    return Row(
      children: [
        const Icon(Icons.analytics_rounded, size: 13, color: Color(0xFF4F8EF7)),
        const SizedBox(width: 5),
        Expanded(
          child: Text(
            snapshot.titleLine,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              color: Colors.white,
              fontSize: fontSize + 0.6,
              fontWeight: FontWeight.w600,
              fontFamily: 'monospace',
            ),
          ),
        ),
        const SizedBox(width: 6),
        _badge(
          snapshot.engineBadge,
          const Color(0xFF1F3B73).withValues(alpha: 0.65),
          const Color(0xFF9AC5FF),
          fontSize - 1.0,
        ),
        const SizedBox(width: 4),
        _badge(
          snapshot.hwBadge,
          snapshot.isHwActive
              ? const Color(0xFF2E7D32).withValues(alpha: 0.55)
              : const Color(0xFF9E6B00).withValues(alpha: 0.55),
          snapshot.isHwActive
              ? const Color(0xFFA5F3B0)
              : const Color(0xFFFFE082),
          fontSize - 1.0,
        ),
        const SizedBox(width: 4),
        _badge(
          snapshot.speedBadge,
          snapshot.isFrameSkipActive
              ? const Color(0xFF9E4B00).withValues(alpha: 0.6)
              : Colors.white.withValues(alpha: 0.14),
          snapshot.isFrameSkipActive ? const Color(0xFFFFD180) : Colors.white,
          fontSize - 1.0,
        ),
        const SizedBox(width: 4),
        InkWell(
          onTap: onClose,
          borderRadius: BorderRadius.circular(10),
          child: const Padding(
            padding: EdgeInsets.all(2),
            child: Icon(Icons.close_rounded, size: 14, color: Colors.white70),
          ),
        ),
      ],
    );
  }

  Widget _badge(String text, Color bg, Color fg, double size) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1.5),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(4),
      ),
      child: Text(
        text,
        style: TextStyle(
          color: fg,
          fontSize: math.max(8.2, size),
          fontWeight: FontWeight.w600,
          fontFamily: 'monospace',
          height: 1.1,
        ),
      ),
    );
  }

  Widget _buildLandscapeBody(double fontSize, double labelWidth) {
    final leftSections = <_StatSection>[
      ...snapshot.fileSections,
      ...snapshot.videoSections,
      ...snapshot.colorVoSections,
    ];
    final rightSections = <_StatSection>[
      ...snapshot.syncSections,
      ...snapshot.dropSections,
      ...snapshot.cacheSections,
      ...snapshot.audioSections,
      ...snapshot.subSections,
    ];

    return IntrinsicHeight(
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(
            child: _buildSectionColumn(leftSections, fontSize, labelWidth),
          ),
          Container(
            width: 1,
            margin: const EdgeInsets.symmetric(horizontal: 10),
            color: Colors.white.withValues(alpha: 0.14),
          ),
          Expanded(
            child: _buildSectionColumn(rightSections, fontSize, labelWidth),
          ),
        ],
      ),
    );
  }

  Widget _buildPortraitBody(double fontSize, double labelWidth) {
    final allSections = <_StatSection>[
      ...snapshot.fileSections,
      ...snapshot.syncSections,
      ...snapshot.videoSections,
      ...snapshot.dropSections,
      ...snapshot.cacheSections,
      ...snapshot.audioSections,
      ...snapshot.colorVoSections,
      ...snapshot.subSections,
    ];
    return _buildSectionColumn(allSections, fontSize, labelWidth);
  }

  Widget _buildSectionColumn(
    List<_StatSection> sections,
    double fontSize,
    double labelWidth,
  ) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (int i = 0; i < sections.length; i++) ...[
          if (i > 0) const SizedBox(height: 5),
          _buildSection(sections[i], fontSize, labelWidth),
        ],
      ],
    );
  }

  Widget _buildSection(
    _StatSection section,
    double fontSize,
    double labelWidth,
  ) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.only(bottom: 1.5),
          child: Row(
            children: [
              Container(
                width: 3,
                height: fontSize,
                decoration: BoxDecoration(
                  color: section.accent,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
              const SizedBox(width: 5),
              Text(
                section.title,
                style: TextStyle(
                  color: section.accent,
                  fontSize: math.max(8.2, fontSize - 0.8),
                  fontWeight: FontWeight.w700,
                  letterSpacing: 0.5,
                  fontFamily: 'monospace',
                  height: 1.15,
                ),
              ),
            ],
          ),
        ),
        for (final row in section.rows)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 0.8),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SizedBox(
                  width: labelWidth,
                  child: Text(
                    row.label,
                    style: TextStyle(
                      color: Colors.white60,
                      fontSize: fontSize,
                      fontFamily: 'monospace',
                      height: 1.25,
                    ),
                  ),
                ),
                const SizedBox(width: 4),
                Expanded(
                  child: Text(
                    row.value,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: row.valueColor ?? Colors.white,
                      fontSize: fontSize,
                      fontFamily: 'monospace',
                      fontFeatures: const [FontFeature.tabularFigures()],
                      height: 1.25,
                    ),
                  ),
                ),
              ],
            ),
          ),
      ],
    );
  }
}
