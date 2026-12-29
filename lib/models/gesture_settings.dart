import 'dart:convert';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import '../services/app_database.dart';

enum GestureAction {
  none('无操作'),
  toggleControls('显示 / 隐藏菜单'),
  playPause('播放 / 暂停'),
  seekBackward10('快退 10 秒'),
  seekForward10('快进 10 秒'),
  speed2x('2.0x 倍速播放'),
  speed1_5x('1.5x 倍速播放'),
  brightness('调节屏幕亮度'),
  volume('调节音量'),
  seekTimeline('调整播放时间轴');

  final String label;
  const GestureAction(this.label);

  static GestureAction fromName(String? name, GestureAction fallback) {
    if (name == null) return fallback;
    for (final v in GestureAction.values) {
      if (v.name == name) return v;
    }
    return fallback;
  }
}

enum HorizontalSeekLimitMode {
  percentOfDuration,
  fixedSeconds;

  static HorizontalSeekLimitMode fromName(String? name) {
    for (final v in HorizontalSeekLimitMode.values) {
      if (v.name == name) return v;
    }
    return HorizontalSeekLimitMode.percentOfDuration;
  }
}

class GestureSettings {
  static const _prefsKey = 'gesture_settings_v1';

  final GestureAction singleTap;
  final GestureAction doubleTapLeft;
  final GestureAction doubleTapCenter;
  final GestureAction doubleTapRight;
  final int doubleTapSideWidthPercent; // 左右双击区域各占屏幕宽度百分比（默认 25%）
  final int doubleTapSeekSeconds; // 双击快进/快退跳转秒数（默认 30 秒）
  final GestureAction longPress;
  final GestureAction leftVerticalDrag;
  final GestureAction rightVerticalDrag;
  final GestureAction horizontalDrag;
  final HorizontalSeekLimitMode horizontalSeekLimitMode;
  final int horizontalSeekMaxPercent; // 默认视频时长的 10%
  final int horizontalSeekMaxSeconds; // 固定秒数上限

  const GestureSettings({
    this.singleTap = GestureAction.toggleControls,
    this.doubleTapLeft = GestureAction.seekBackward10,
    this.doubleTapCenter = GestureAction.playPause,
    this.doubleTapRight = GestureAction.seekForward10,
    this.doubleTapSideWidthPercent = 25,
    this.doubleTapSeekSeconds = 30,
    this.longPress = GestureAction.speed2x,
    this.leftVerticalDrag = GestureAction.brightness,
    this.rightVerticalDrag = GestureAction.volume,
    this.horizontalDrag = GestureAction.seekTimeline,
    this.horizontalSeekLimitMode = HorizontalSeekLimitMode.percentOfDuration,
    this.horizontalSeekMaxPercent = 10,
    this.horizontalSeekMaxSeconds = 180,
  });

  GestureSettings copyWith({
    GestureAction? singleTap,
    GestureAction? doubleTapLeft,
    GestureAction? doubleTapCenter,
    GestureAction? doubleTapRight,
    int? doubleTapSideWidthPercent,
    int? doubleTapSeekSeconds,
    GestureAction? longPress,
    GestureAction? leftVerticalDrag,
    GestureAction? rightVerticalDrag,
    GestureAction? horizontalDrag,
    HorizontalSeekLimitMode? horizontalSeekLimitMode,
    int? horizontalSeekMaxPercent,
    int? horizontalSeekMaxSeconds,
  }) {
    return GestureSettings(
      singleTap: singleTap ?? this.singleTap,
      doubleTapLeft: doubleTapLeft ?? this.doubleTapLeft,
      doubleTapCenter: doubleTapCenter ?? this.doubleTapCenter,
      doubleTapRight: doubleTapRight ?? this.doubleTapRight,
      doubleTapSideWidthPercent:
          (doubleTapSideWidthPercent ?? this.doubleTapSideWidthPercent)
              .clamp(10, 45),
      doubleTapSeekSeconds:
          (doubleTapSeekSeconds ?? this.doubleTapSeekSeconds).clamp(5, 120),
      longPress: longPress ?? this.longPress,
      leftVerticalDrag: leftVerticalDrag ?? this.leftVerticalDrag,
      rightVerticalDrag: rightVerticalDrag ?? this.rightVerticalDrag,
      horizontalDrag: horizontalDrag ?? this.horizontalDrag,
      horizontalSeekLimitMode:
          horizontalSeekLimitMode ?? this.horizontalSeekLimitMode,
      horizontalSeekMaxPercent:
          (horizontalSeekMaxPercent ?? this.horizontalSeekMaxPercent).clamp(1, 100),
      horizontalSeekMaxSeconds:
          (horizontalSeekMaxSeconds ?? this.horizontalSeekMaxSeconds).clamp(10, 3600),
    );
  }

  Map<String, dynamic> toJson() => {
        'singleTap': singleTap.name,
        'doubleTapLeft': doubleTapLeft.name,
        'doubleTapCenter': doubleTapCenter.name,
        'doubleTapRight': doubleTapRight.name,
        'doubleTapSideWidthPercent': doubleTapSideWidthPercent,
        'doubleTapSeekSeconds': doubleTapSeekSeconds,
        'longPress': longPress.name,
        'leftVerticalDrag': leftVerticalDrag.name,
        'rightVerticalDrag': rightVerticalDrag.name,
        'horizontalDrag': horizontalDrag.name,
        'horizontalSeekLimitMode': horizontalSeekLimitMode.name,
        'horizontalSeekMaxPercent': horizontalSeekMaxPercent,
        'horizontalSeekMaxSeconds': horizontalSeekMaxSeconds,
      };

  factory GestureSettings.fromJson(Map<String, dynamic> json) {
    return GestureSettings(
      singleTap: GestureAction.fromName(
          json['singleTap'] as String?, GestureAction.toggleControls),
      doubleTapLeft: GestureAction.fromName(
          json['doubleTapLeft'] as String?, GestureAction.seekBackward10),
      doubleTapCenter: GestureAction.fromName(
          json['doubleTapCenter'] as String?, GestureAction.playPause),
      doubleTapRight: GestureAction.fromName(
          json['doubleTapRight'] as String?, GestureAction.seekForward10),
      doubleTapSideWidthPercent:
          ((json['doubleTapSideWidthPercent'] as num?)?.toInt() ?? 25)
              .clamp(10, 45),
      doubleTapSeekSeconds:
          ((json['doubleTapSeekSeconds'] as num?)?.toInt() ?? 30)
              .clamp(5, 120),
      longPress: GestureAction.fromName(
          json['longPress'] as String?, GestureAction.speed2x),
      leftVerticalDrag: GestureAction.fromName(
          json['leftVerticalDrag'] as String?, GestureAction.brightness),
      rightVerticalDrag: GestureAction.fromName(
          json['rightVerticalDrag'] as String?, GestureAction.volume),
      horizontalDrag: GestureAction.fromName(
          json['horizontalDrag'] as String?, GestureAction.seekTimeline),
      horizontalSeekLimitMode: HorizontalSeekLimitMode.fromName(
          json['horizontalSeekLimitMode'] as String?),
      horizontalSeekMaxPercent:
          ((json['horizontalSeekMaxPercent'] as num?)?.toInt() ?? 10).clamp(1, 100),
      horizontalSeekMaxSeconds:
          ((json['horizontalSeekMaxSeconds'] as num?)?.toInt() ?? 180).clamp(10, 3600),
    );
  }

  static Future<GestureSettings> load() async {
    final raw = await AppDatabase.instance.getKv(_prefsKey);
    if (raw == null || raw.isEmpty) return const GestureSettings();
    try {
      return GestureSettings.fromJson(jsonDecode(raw) as Map<String, dynamic>);
    } catch (_) {
      return const GestureSettings();
    }
  }

  Future<void> save() async {
    await AppDatabase.instance.setKv(_prefsKey, jsonEncode(toJson()));
  }
}
