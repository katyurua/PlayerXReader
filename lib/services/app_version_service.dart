import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// 全局应用版本读取服务：从原生 PackageInfo 读取 pubspec.yaml 中的 versionName，
/// 实现全项目仅维护 pubspec.yaml 单一版本号来源。
class AppVersionService {
  AppVersionService._();
  static final AppVersionService instance = AppVersionService._();

  static const MethodChannel _channel = MethodChannel(
    'com.katyurua.playerxreader/bg_playback',
  );

  String _version = '1.0.5';
  String get version => _version;

  Future<void> init() async {
    if (!Platform.isAndroid) return;
    try {
      final v = await _channel.invokeMethod<String>('getAppVersion');
      if (v != null && v.trim().isNotEmpty) {
        _version = v.trim();
      }
    } catch (e) {
      debugPrint('[APP_VERSION_SERVICE] 捕获异常(L25): $e');
    }
  }
}
