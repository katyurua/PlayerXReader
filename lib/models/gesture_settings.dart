import 'dart:convert';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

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

class GestureSettings {
  static const _prefsKey = 'gesture_settings_v1';

  final GestureAction singleTap;
  final GestureAction doubleTapLeft;
  final GestureAction doubleTapRight;
  final GestureAction longPress;
  final GestureAction leftVerticalDrag;
  final GestureAction rightVerticalDrag;
  final GestureAction horizontalDrag;

  const GestureSettings({
    this.singleTap = GestureAction.toggleControls,
    this.doubleTapLeft = GestureAction.playPause,
    this.doubleTapRight = GestureAction.playPause,
    this.longPress = GestureAction.speed2x,
    this.leftVerticalDrag = GestureAction.brightness,
    this.rightVerticalDrag = GestureAction.volume,
    this.horizontalDrag = GestureAction.seekTimeline,
  });

  GestureSettings copyWith({
    GestureAction? singleTap,
    GestureAction? doubleTapLeft,
    GestureAction? doubleTapRight,
    GestureAction? longPress,
    GestureAction? leftVerticalDrag,
    GestureAction? rightVerticalDrag,
    GestureAction? horizontalDrag,
  }) {
    return GestureSettings(
      singleTap: singleTap ?? this.singleTap,
      doubleTapLeft: doubleTapLeft ?? this.doubleTapLeft,
      doubleTapRight: doubleTapRight ?? this.doubleTapRight,
      longPress: longPress ?? this.longPress,
      leftVerticalDrag: leftVerticalDrag ?? this.leftVerticalDrag,
      rightVerticalDrag: rightVerticalDrag ?? this.rightVerticalDrag,
      horizontalDrag: horizontalDrag ?? this.horizontalDrag,
    );
  }

  Map<String, dynamic> toJson() => {
        'singleTap': singleTap.name,
        'doubleTapLeft': doubleTapLeft.name,
        'doubleTapRight': doubleTapRight.name,
        'longPress': longPress.name,
        'leftVerticalDrag': leftVerticalDrag.name,
        'rightVerticalDrag': rightVerticalDrag.name,
        'horizontalDrag': horizontalDrag.name,
      };

  factory GestureSettings.fromJson(Map<String, dynamic> json) {
    return GestureSettings(
      singleTap: GestureAction.fromName(
          json['singleTap'] as String?, GestureAction.toggleControls),
      doubleTapLeft: GestureAction.fromName(
          json['doubleTapLeft'] as String?, GestureAction.playPause),
      doubleTapRight: GestureAction.fromName(
          json['doubleTapRight'] as String?, GestureAction.playPause),
      longPress: GestureAction.fromName(
          json['longPress'] as String?, GestureAction.speed2x),
      leftVerticalDrag: GestureAction.fromName(
          json['leftVerticalDrag'] as String?, GestureAction.brightness),
      rightVerticalDrag: GestureAction.fromName(
          json['rightVerticalDrag'] as String?, GestureAction.volume),
      horizontalDrag: GestureAction.fromName(
          json['horizontalDrag'] as String?, GestureAction.seekTimeline),
    );
  }

  static Future<GestureSettings> load() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_prefsKey);
    if (raw == null || raw.isEmpty) return const GestureSettings();
    try {
      return GestureSettings.fromJson(jsonDecode(raw) as Map<String, dynamic>);
    } catch (_) {
      return const GestureSettings();
    }
  }

  Future<void> save() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_prefsKey, jsonEncode(toJson()));
  }
}
