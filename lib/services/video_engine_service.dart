import 'dart:io';

import 'package:flutter/services.dart';

import '../models/playback_settings.dart';
import 'app_database.dart';
import 'app_logger.dart';

/// 视频核心选择与进程级重启管理服务。
///
/// 每次 App 冷启动时锁定 [bootCore]；用户在实验设置中切换核心后，
/// 必须通过原生 [restartApp] 冷启动重启进程才能切换底层引擎。
class VideoEngineService {
  VideoEngineService._();
  static final VideoEngineService instance = VideoEngineService._();

  static const String _kvKey = 'video_engine_core_v1';
  static const MethodChannel _channel = MethodChannel(
    'com.katyurua.playerxreader/bg_playback',
  );

  VideoEngineCore _bootCore = VideoEngineCore.mediaKitDefault;
  VideoEngineCore _selectedCore = VideoEngineCore.mediaKitDefault;
  bool _initialized = false;

  /// 本次进程启动时锁定的视频核心。
  VideoEngineCore get bootCore => _bootCore;

  /// 当前持久化保存的视频核心（切换后在重启前可能与 [bootCore] 不同）。
  VideoEngineCore get selectedCore => _selectedCore;

  /// 是否已切换核心但尚未重启。
  bool get needsRestart => _selectedCore != _bootCore;

  /// 当前 APK 中实际可运行的核心；若所选实验核心尚未编译进原生层，则安全回退到默认核心。
  VideoEngineCore get activeEffectiveCore =>
      _bootCore.isReadyInBuild ? _bootCore : VideoEngineCore.mediaKitDefault;

  /// 当前启动核心是否因原生库尚未集成而触发了安全回退。
  bool get usingFallback => !_bootCore.isReadyInBuild;

  /// 启动时读取一次并锁定 [bootCore]。
  Future<void> init({PlaybackSettings? playbackSettings}) async {
    if (_initialized) return;
    _initialized = true;

    VideoEngineCore loaded =
        playbackSettings?.videoEngineCore ?? VideoEngineCore.mediaKitDefault;
    try {
      final raw = await AppDatabase.instance.getKv(_kvKey);
      if (raw != null && raw.trim().isNotEmpty) {
        loaded = VideoEngineCore.fromStorageKey(raw.trim());
      }
    } catch (_) {}

    _bootCore = loaded;
    _selectedCore = loaded;
    AppLogger.instance.log(
      'ENGINE',
      '启动锁定视频核心: boot=${_bootCore.name}, effective=${activeEffectiveCore.name}, fallback=$usingFallback',
    );
  }

  /// 保存新的视频核心选择（同步更新 KV 与 [PlaybackSettings]），不改变当前进程的 [bootCore]。
  Future<void> selectCore(VideoEngineCore core) async {
    _selectedCore = core;
    await AppDatabase.instance.setKv(_kvKey, core.name);
    final ps = await PlaybackSettings.load();
    await ps.copyWith(videoEngineCore: core).save();
    AppLogger.instance.log(
      'ENGINE',
      '已选择视频核心: ${core.name} (当前运行=${_bootCore.name}, 需重启=$needsRestart)',
    );
  }

  /// 取消待重启的切换，恢复为当前进程正在运行的核心。
  Future<void> revertToBootCore() async {
    await selectCore(_bootCore);
  }

  /// 调用 Android 原生冷启动重启应用，确保新视频核心在干净进程中初始化。
  Future<bool> restartApp() async {
    if (!Platform.isAndroid) return false;
    try {
      AppLogger.instance.log(
        'ENGINE',
        '正在执行应用冷启动重启以切换视频核心 -> ${_selectedCore.name}',
      );
      final ok = await _channel.invokeMethod<bool>('restartApp');
      return ok ?? true;
    } catch (e) {
      AppLogger.instance.log('ENGINE', '应用重启失败: $e');
      return false;
    }
  }
}
