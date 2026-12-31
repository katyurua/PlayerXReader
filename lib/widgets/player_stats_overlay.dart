import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:media_kit/media_kit.dart';

import '../models/playback_settings.dart';

part 'player_stats_overlay_snapshot.dart';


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
