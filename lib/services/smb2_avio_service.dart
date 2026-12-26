import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';

import '../models/browser_item.dart';
import '../models/smb_settings.dart';
import '../utils/cache_key_utils.dart';
import 'app_logger.dart';
import 'smb_config_registry.dart';
import 'smb2_native_config_service.dart';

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
  // Each preview worker owns its own AVFormatContext/AVCodecContext and SMB
  // connection. Latest-Wins cancellation is intentionally scoped to a slot;
  // one worker must never cancel another worker's in-flight extraction.
  static const int _previewSessionSlots = 3;

  String _sessionKey(BrowserItem item, int slot) {
    final serverId = item.smbServerId ?? '';
    return '$serverId|${item.path}|w${slot.clamp(0, _previewSessionSlots - 1)}';
  }

  List<String> _allSessionKeys(BrowserItem item) {
    final base = '${item.smbServerId}|${item.path}';
    return <String>[
      base, // release any session created by the previous Phase 3 build
      for (var slot = 0; slot < _previewSessionSlots; slot++) '$base|w$slot',
    ];
  }

  Smb2AvioService._();
  static final Smb2AvioService instance = Smb2AvioService._();

  static const MethodChannel _channel = MethodChannel(
    'com.katyurua.playerxreader/smb2_avio',
  );

  int _bucketMs = 1000;

  bool get isSupportedPlatform => Platform.isAndroid; // SMB AVIO is the production backend.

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
    if (!isSupportedPlatform ||
        item.sourceType != MediaSourceType.smb ||
        item.smbServerId == null ||
        item.smbServerId!.isEmpty) {
      return 0;
    }
    final serverId = item.smbServerId!;
    final server = SmbConfigRegistry.instance.get(serverId);
    if (server == null) return 0;
    await Smb2NativeConfigService.instance.syncServerConfig(server);
    try {
      final durationMs = await _channel.invokeMethod<int>(
        'probeDuration',
        {
          'sessionKey': _sessionKey(item, 0),
          'serverId': serverId,
          'smbPath': item.path,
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
    int sessionSlot = 0,
  }) async {
    if (!isSupportedPlatform ||
        item.sourceType != MediaSourceType.smb ||
        item.smbServerId == null ||
        item.smbServerId!.isEmpty) {
      return null;
    }

    final srv = SmbConfigRegistry.instance.get(item.smbServerId!);
    if (srv == null) return null;
    await Smb2NativeConfigService.instance.syncServerConfig(srv);

    final sessionKey = _sessionKey(item, sessionSlot);
    final fileHash = CacheKeyUtils.safeFileStem(item.cacheKey);

    try {
      final res = await _channel.invokeMapMethod<String, dynamic>(
        'extractKeyframe',
        {
          'sessionKey': sessionKey,
          'serverId': item.smbServerId!,
          'smbPath': item.path,
          'fileHash': fileHash,
          'targetMs': targetMs,
          'maxEdge': maxEdge,
          'quality': quality,
          'useBucket': useBucket,
        },
      );
      if (res == null || res['ok'] != true) {
        final cancelled = res?['cancelled'] == true;
        if (!cancelled) {
          AppLogger.instance.log(
            'SMB2_AVIO',
            '关键帧提取未命中(${item.name} @${targetMs}ms, session=w${sessionSlot}, bucket=${_bucketMs}ms): reason=${res?['reason'] ?? '-'} err=${res?['error'] ?? '-'}',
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

  Future<void> cancelSession(BrowserItem item) async {
    if (!Platform.isAndroid || item.smbServerId == null) return;
    // Cancel the three independent preview workers, plus the legacy unsuffixed
    // session key left by an in-place upgrade from the first Phase 3 build.
    for (final sessionKey in _allSessionKeys(item)) {
      try {
        await _channel.invokeMethod('cancelSession', {'sessionKey': sessionKey});
      } catch (_) {}
    }
  }

  Future<void> releaseSession(BrowserItem item) async {
    if (!Platform.isAndroid || item.smbServerId == null) return;
    for (final sessionKey in _allSessionKeys(item)) {
      try {
        await _channel.invokeMethod('releaseSession', {'sessionKey': sessionKey});
      } catch (_) {}
    }
  }

  Future<void> clearDiskCache() async {
    if (!Platform.isAndroid) return;
    try {
      await _channel.invokeMethod('clearDiskCache');
      AppLogger.instance.log('SMB2_AVIO', '已清理磁盘二级关键帧缓存');
    } catch (_) {}
  }
}
