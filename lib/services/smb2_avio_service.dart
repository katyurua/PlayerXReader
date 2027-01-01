import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';

import '../models/browser_item.dart';
import '../models/smb_settings.dart';
import '../utils/cache_key_utils.dart';
import 'app_logger.dart';
import 'smb_config_registry.dart';
import 'smb2_native_config_service.dart';
import 'smb_stream_proxy.dart';

class Smb2AvioKeyframeResult {
  final Uint8List bytes;
  final int keyframePtsMs;
  final int durationMs;
  final String source; // 'disk_l2' | 'libsmb2_avio'
  final int smbBytesRead;
  final int cacheHits;
  final int cacheMisses;
  final int elapsedMs;

  const Smb2AvioKeyframeResult({
    required this.bytes,
    required this.keyframePtsMs,
    required this.durationMs,
    required this.source,
    this.smbBytesRead = 0,
    this.cacheHits = 0,
    this.cacheMisses = 0,
    this.elapsedMs = 0,
  });
}

/// libsmb2 (NDK) + FFmpeg 自定义 AVIO 高速关键帧预览服务。
/// SMB-only frame extraction through the reusable native FFmpeg AVIO session.
/// Server configuration and raw filesystem/range I/O are owned by separate
/// services so thumbnail scheduling does not depend on the filesystem facade.
class Smb2AvioService {
  Smb2AvioService._();
  static final Smb2AvioService instance = Smb2AvioService._();

  static const MethodChannel _channel = MethodChannel(
    'com.katyurua.playerxreader/smb2_avio',
  );
  static const String _localServerId = '__local__';
  static const String _httpServerId = '__http__';

  int _bucketMs = 1000;

  bool get isSupportedPlatform => Platform.isAndroid;

  bool canHandleItem(BrowserItem item) {
    if (!isSupportedPlatform) return false;
    switch (item.sourceType) {
      case MediaSourceType.smb:
        return item.smbServerId != null && item.smbServerId!.isNotEmpty;
      case MediaSourceType.local:
        return item.path.isNotEmpty;
      case MediaSourceType.webdav:
        return item.smbServerId != null &&
            item.smbServerId!.isNotEmpty &&
            SmbStreamProxy.instance.activePort > 0;
    }
  }

  String _sessionKeyFor(BrowserItem item, String sessionSuffix) {
    final prefix = switch (item.sourceType) {
      MediaSourceType.smb => item.smbServerId ?? '',
      MediaSourceType.local => _localServerId,
      MediaSourceType.webdav => _httpServerId,
    };
    return '$prefix|${item.path}$sessionSuffix';
  }

  Future<({String serverId, String path})?> _resolveSource(
    BrowserItem item,
  ) async {
    if (!canHandleItem(item)) return null;
    switch (item.sourceType) {
      case MediaSourceType.smb:
        final serverId = item.smbServerId!;
        final srv = SmbConfigRegistry.instance.get(serverId);
        if (srv == null) return null;
        await Smb2NativeConfigService.instance.syncServerConfig(srv);
        return (serverId: serverId, path: item.path);
      case MediaSourceType.local:
        return (serverId: _localServerId, path: item.path);
      case MediaSourceType.webdav:
        final url = SmbStreamProxy.instance.buildUrl(
          serverId: item.smbServerId!,
          smbPath: item.path,
          size: item.size,
          isPreview: true,
          isWebDav: true,
        );
        return (serverId: _httpServerId, path: url);
    }
  }

  Future<void> reloadSettings() async {
    final s = await SmbSettings.load();
    _bucketMs = s.avioBucketMs;
    if (!Platform.isAndroid) return;
    try {
      await _channel.invokeMethod('configure', {
        'blockSizeKb': s.avioBlockKb,
        'maxCacheBlocks': 64,
        'avioBufferKb': s.avioBufferKb,
        'probesizeKb': 1024,
        'analyzeDurationMs': 1000,
        'bucketMs': s.avioBucketMs,
        'pinEdgeBlocks': 2,
        'decodeThreads': 2,
        'maxDiskCacheMb': s.avioDiskCacheMb,
      });
      AppLogger.instance.log(
        'SMB2_AVIO',
        'AVIO 参数: block=${s.avioBlockKb}KB avioBuf=${s.avioBufferKb}KB bucket=${s.avioBucketMs}ms disk=${s.avioDiskCacheMb}MB',
      );
    } catch (e) {
      AppLogger.instance.log('SMB2_AVIO', '同步配置异常: $e');
    }
  }

  /// Probe media duration through the same reusable AVIO context used by
  /// frame extraction. This avoids a separate FFprobe/HTTP open on SMB files.
  Future<int> probeDurationMs(BrowserItem item) async {
    final source = await _resolveSource(item);
    if (source == null) return 0;
    try {
      final durationMs = await _channel.invokeMethod<int>(
        'probeDuration',
        {
          'sessionKey': _sessionKeyFor(item, ''),
          'serverId': source.serverId,
          'smbPath': source.path,
        },
      );
      return durationMs ?? 0;
    } catch (error) {
      AppLogger.instance.log(
        'SMB2_AVIO',
        '时长探测失败(${item.name}): $error',
      );
      return 0;
    }
  }

  /// 通过复用的 libsmb2 + FFmpeg AVIO 会话获取 SMB 视频目标时间点附近的关键帧。
  /// 返回 null 表示原生抽帧失败；SMB 调用方不得退回旧的 Dart SMB 传输栈。
  Future<Smb2AvioKeyframeResult?> extractKeyframe({
    required BrowserItem item,
    required int targetMs,
    int maxEdge = 320,
    int quality = 78,
    bool useBucket = true,
    bool latestWins = true,
    String sessionSuffix = '',
  }) async {
    final source = await _resolveSource(item);
    if (source == null) return null;

    final sessionKey = _sessionKeyFor(item, sessionSuffix);
    final fileHash = CacheKeyUtils.safeFileStem(item.cacheKey);

    try {
      final res = await _channel.invokeMapMethod<String, dynamic>(
        'extractKeyframe',
        {
          'sessionKey': sessionKey,
          'serverId': source.serverId,
          'smbPath': source.path,
          'fileHash': fileHash,
          'targetMs': targetMs,
          'maxEdge': maxEdge,
          'quality': quality,
          'useBucket': useBucket,
          'latestWins': latestWins,
        },
      );
      if (res == null || res['ok'] != true) {
        final cancelled = res?['cancelled'] == true;
        if (!cancelled) {
          AppLogger.instance.log(
            'SMB2_AVIO',
            '关键帧提取未命中(${item.name} @${targetMs}ms, bucket=${_bucketMs}ms): reason=${res?['reason'] ?? '-'} err=${res?['error'] ?? '-'}',
          );
        }
        return null;
      }

      final bytes = res['bytes'] as Uint8List?;
      if (bytes == null || bytes.isEmpty) return null;

      return Smb2AvioKeyframeResult(
        bytes: bytes,
        keyframePtsMs: (res['keyframePtsMs'] as num?)?.toInt() ?? targetMs,
        durationMs: (res['durationMs'] as num?)?.toInt() ?? 0,
        source: res['source'] as String? ?? 'libsmb2_avio',
        smbBytesRead: (res['smbBytesRead'] as num?)?.toInt() ?? 0,
        cacheHits: (res['cacheHits'] as num?)?.toInt() ?? 0,
        cacheMisses: (res['cacheMisses'] as num?)?.toInt() ?? 0,
        elapsedMs: (res['elapsedMs'] as num?)?.toInt() ?? 0,
      );
    } catch (e) {
      AppLogger.instance.log('SMB2_AVIO', '调用 extractKeyframe 异常(${item.name}): $e');
      return null;
    }
  }

  Future<void> cancelSession(
    BrowserItem item, {
    String sessionSuffix = '',
  }) async {
    if (!Platform.isAndroid) return;
    if (item.sourceType == MediaSourceType.smb && item.smbServerId == null) return;
    try {
      await _channel.invokeMethod('cancelSession', {
        'sessionKey': _sessionKeyFor(item, sessionSuffix),
      });
    } catch (e) {
      AppLogger.instance.log('SMB2_AVIO_SERVICE', '捕获异常(L223): $e');
    }
  }

  Future<void> releaseSession(
    BrowserItem item, {
    String sessionSuffix = '',
  }) async {
    if (!Platform.isAndroid) return;
    if (item.sourceType == MediaSourceType.smb && item.smbServerId == null) return;
    try {
      await _channel.invokeMethod('releaseSession', {
        'sessionKey': _sessionKeyFor(item, sessionSuffix),
      });
    } catch (e) {
      AppLogger.instance.log('SMB2_AVIO_SERVICE', '捕获异常(L236): $e');
    }
  }

  Future<void> clearDiskCache() async {
    if (!Platform.isAndroid) return;
    try {
      await _channel.invokeMethod('clearDiskCache');
      AppLogger.instance.log('SMB2_AVIO', '已清理磁盘二级关键帧缓存');
    } catch (e) {
      AppLogger.instance.log('SMB2_AVIO_SERVICE', '捕获异常(L244): $e');
    }
  }
}
