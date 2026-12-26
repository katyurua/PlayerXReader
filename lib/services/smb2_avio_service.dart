import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';

import '../models/browser_item.dart';
import '../models/smb_server.dart';
import '../models/smb_settings.dart';
import '../utils/cache_key_utils.dart';
import 'app_logger.dart';
import 'smb_service.dart';

class Smb2AvioKeyframeResult {
  final Uint8List bytes;
  final int keyframePtsMs;
  final int durationMs;
  final String source; // 'disk_l2' | 'libsmb2_avio' | 'trickplay'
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

/// 服务端预生成预览图（Trickplay / BIF / Sprite Sheet）优先查询钩子。
/// 若外接 Jellyfin/Emby/群晖/极空间等媒体服务器索引，可在此处注册回调直接返回图片字节。
typedef TrickplayFrameProvider = Future<Uint8List?> Function(
  BrowserItem item,
  int targetMs,
);

/// libsmb2 (NDK) + FFmpeg 自定义 AVIO 高速关键帧预览服务。
/// 完整覆盖四大核心技术点与进阶优化：
/// 1. AVDISCARD_NONKEY 仅解关键帧 + SWS_FAST_BILINEAR 快速缩放；
/// 2. 独立 SMB2 文件句柄 + 对齐分块 LRU 预读缓存 + probesize/analyze_duration 限制；
/// 3. 复用 AVFormatContext/AVCodecContext + 首尾索引块固定常驻（O(1) Seek）；
/// 4. Latest-Wins 合并取消 + interrupt_callback 中断旧读取 + 时间戳量化 (Bucket)；
/// 5. avio_alloc_context 缓冲调优 + 磁盘二级 WebP 缓存 + 服务端 Trickplay/BIF 优先入口。
class Smb2AvioService {
  Smb2AvioService._();
  static final Smb2AvioService instance = Smb2AvioService._();

  static const MethodChannel _channel = MethodChannel(
    'com.katyurua.playerxreader/smb2_avio',
  );

  bool _enabled = true;
  bool _fsEnabled = true;
  bool _rangeStreamEnabled = false;
  bool? _cachedAvailable;
  int _bucketMs = 1000;
  TrickplayFrameProvider? trickplayProvider;

  bool get isEnabled => _enabled && Platform.isAndroid;
  bool get isFsEnabled => _fsEnabled && Platform.isAndroid;
  bool get isRangeStreamEnabled => _rangeStreamEnabled && Platform.isAndroid;

  Future<bool> isAvailable({bool forceRefresh = false}) async {
    if (!Platform.isAndroid) return false;
    if (!forceRefresh && _cachedAvailable != null) return _cachedAvailable!;
    try {
      final res = await _channel.invokeMethod<bool>('isAvailable');
      _cachedAvailable = res ?? false;
      AppLogger.instance.log('SMB2_AVIO', '原生后端可用性检查: available=$_cachedAvailable');
      return _cachedAvailable!;
    } catch (e) {
      _cachedAvailable = false;
      AppLogger.instance.log('SMB2_AVIO', '检查原生后端失败: $e');
      return false;
    }
  }

  Future<void> reloadSettings() async {
    final s = await SmbSettings.load();
    _enabled = s.expLibsmb2AvioEnabled;
    _fsEnabled = s.expLibsmb2FsEnabled;
    _rangeStreamEnabled = s.expLibsmb2StreamEnabled;
    _bucketMs = s.expLibsmb2AvioBucketMs;
    if (!Platform.isAndroid) return;
    try {
      await _channel.invokeMethod('setEnabled', {'enabled': _enabled});
      await _channel.invokeMethod('configure', {
        'blockSizeKb': s.expLibsmb2AvioBlockKb,
        'maxCacheBlocks': 64,
        'avioBufferKb': s.expLibsmb2AvioBufferKb,
        'probesizeKb': 1024,
        'analyzeDurationMs': 1000,
        'bucketMs': s.expLibsmb2AvioBucketMs,
        'pinEdgeBlocks': 2,
        'decodeThreads': 2,
        'maxDiskCacheMb': s.expLibsmb2AvioDiskCacheMb,
      });
      AppLogger.instance.log(
        'SMB2_AVIO',
        '同步配置: enabled=$_enabled block=${s.expLibsmb2AvioBlockKb}KB avioBuf=${s.expLibsmb2AvioBufferKb}KB bucket=${s.expLibsmb2AvioBucketMs}ms disk=${s.expLibsmb2AvioDiskCacheMb}MB',
      );
    } catch (e) {
      AppLogger.instance.log('SMB2_AVIO', '同步配置异常: $e');
    }
  }

  Future<void> syncServerConfig(SmbServerConfig srv) async {
    if (!Platform.isAndroid || (!_enabled && !_fsEnabled && !_rangeStreamEnabled)) return;
    try {
      await _channel.invokeMethod('syncSmbConfigs', {
        'configs': [
          {
            'id': srv.id,
            'host': srv.host,
            'port': srv.port,
            'share': srv.share,
            'username': srv.username,
            'password': srv.password,
            'domain': srv.domain,
            'timeoutSec': 30,
          }
        ],
      });
    } catch (e) {
      AppLogger.instance.log('SMB2_AVIO', '同步服务器配置失败(${srv.id}): $e');
    }
  }

  /// SMB ZIP/WebView comic and random-access consumers can use native libsmb2
  /// reads while retaining Dart ZIP metadata/decode transforms as a fallback.
  Future<Uint8List?> readRangeNative({
    required String serverId,
    required String smbPath,
    required int offset,
    required int length,
  }) async {
    if (!isRangeStreamEnabled || serverId.isEmpty || smbPath.isEmpty ||
        offset < 0 || length <= 0 || length > 4 * 1024 * 1024) {
      return null;
    }
    final cfg = SmbService.instance.getConfig(serverId);
    if (cfg == null) return null;
    await syncServerConfig(cfg);
    try {
      // readRange itself opens/looks up the persistent native reader; avoid
      // a second MethodChannel/JNI round-trip for every ZIP directory chunk.
      final res = await _channel.invokeMapMethod<String, dynamic>(
        'readRange',
        {
          'serverId': serverId,
          'smbPath': smbPath,
          'offset': offset,
          'length': length,
        },
      );
      if (res == null || res['ok'] != true) return null;
      final bytes = res['bytes'] as Uint8List?;
      return bytes == null || bytes.isEmpty ? null : bytes;
    } catch (e) {
      AppLogger.instance.log('SMB2_RANGE', 'native range read fallback: $e');
      return null;
    }
  }

  /// Releases the persistent native Range reader when a playback session ends.
  Future<void> releaseRangeFileNative({
    required String serverId,
    required String smbPath,
  }) async {
    if (!Platform.isAndroid || serverId.isEmpty || smbPath.isEmpty) return;
    try {
      await _channel.invokeMethod('releaseRangeFile', {
        'serverId': serverId,
        'smbPath': smbPath,
      });
    } catch (e) {
      AppLogger.instance.log('SMB2_RANGE', 'release native range reader failed: $e');
    }
  }

  /// Reads one SMB ZIP member through C++ libsmb2 and inflates it natively.
  /// The decoded page is returned to Dart for Flutter image rendering; WebView
  /// pages use the native HTTP proxy path and do not cross the Dart channel.
  Future<Uint8List?> readZipEntryNative({
    required String serverId,
    required String smbPath,
    required int localHeaderOffset,
    required int compressedSize,
    required int uncompressedSize,
    required int compressionMethod,
  }) async {
    if (!isRangeStreamEnabled || serverId.isEmpty || smbPath.isEmpty ||
        localHeaderOffset < 0 || compressedSize < 0 ||
        compressedSize > 64 * 1024 * 1024 || uncompressedSize < 0 ||
        uncompressedSize > 64 * 1024 * 1024 ||
        (compressionMethod != 0 && compressionMethod != 8)) {
      return null;
    }
    final cfg = SmbService.instance.getConfig(serverId);
    if (cfg == null) return null;
    await syncServerConfig(cfg);
    try {
      final res = await _channel.invokeMapMethod<String, dynamic>(
        'readZipEntry',
        {
          'serverId': serverId,
          'smbPath': smbPath,
          'localHeaderOffset': localHeaderOffset,
          'compressedSize': compressedSize,
          'uncompressedSize': uncompressedSize,
          'compressionMethod': compressionMethod,
        },
      );
      if (res == null || res['ok'] != true) return null;
      final bytes = res['bytes'] as Uint8List?;
      return bytes == null || bytes.isEmpty ? null : bytes;
    } catch (e) {
      AppLogger.instance.log('SMB2_RANGE', 'native ZIP inflate fallback: $e');
      return null;
    }
  }

  Future<bool> registerNativeZipSource({
    required String token,
    required String serverId,
    required String smbPath,
    required List<Map<String, dynamic>> entries,
  }) async {
    if (!isRangeStreamEnabled || !Platform.isAndroid || entries.isEmpty) return false;
    final cfg = SmbService.instance.getConfig(serverId);
    if (cfg == null) return false;
    await syncServerConfig(cfg);
    try {
      final res = await _channel.invokeMapMethod<String, dynamic>(
        'registerNativeZipSource',
        {
          'token': token,
          'serverId': serverId,
          'smbPath': smbPath,
          'entries': entries,
        },
      );
      final ok = res?['ok'] == true;
      AppLogger.instance.log('SMB2_RANGE', 'register ZIP source token=$token pages=${entries.length} ok=$ok');
      return ok;
    } catch (e) {
      AppLogger.instance.log('SMB2_RANGE', 'register ZIP source failed: $e');
      return false;
    }
  }

  Future<void> unregisterNativeZipSource(String token) async {
    if (!Platform.isAndroid || token.isEmpty) return;
    try {
      await _channel.invokeMethod('unregisterNativeZipSource', {'token': token});
    } catch (_) {}
  }

  /// 高速获取指定 SMB 视频目标时间点附近的关键帧预览图。
  /// 返回 null 时调用方可自动回退到现有 FFmpeg / HTTP 代理链路。
  Future<Smb2AvioKeyframeResult?> extractKeyframe({
    required BrowserItem item,
    required int targetMs,
    int maxEdge = 320,
    int quality = 78,
    bool useBucket = true,
  }) async {
    if (!isEnabled ||
        item.sourceType != MediaSourceType.smb ||
        item.smbServerId == null ||
        item.smbServerId!.isEmpty) {
      return null;
    }

    // 进阶技巧：优先尝试服务端预生成 Trickplay / BIF / 雪碧图
    final tp = trickplayProvider;
    if (tp != null) {
      try {
        final tpBytes = await tp(item, targetMs);
        if (tpBytes != null && tpBytes.isNotEmpty) {
          AppLogger.instance.log(
            'SMB2_AVIO',
            'Trickplay 预生成图命中: ${item.name} @${targetMs}ms (${tpBytes.length}B)',
          );
          return Smb2AvioKeyframeResult(
            bytes: tpBytes,
            keyframePtsMs: targetMs,
            durationMs: 0,
            source: 'trickplay',
          );
        }
      } catch (e) {
        AppLogger.instance.log('SMB2_AVIO', 'Trickplay 钩子异常(${item.name}): $e');
      }
    }

    final srv = SmbService.instance.getConfig(item.smbServerId!);
    if (srv == null) return null;
    await syncServerConfig(srv);

    final sessionKey = '${item.smbServerId}|${item.path}';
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

  /// 直接从已打开的 libsmb2 + FFmpeg 9.1 AVFormatContext 容器索引表（MKV Cues / MP4 stss）
  /// 读取关键帧时间戳（零全片扫描）。失败或无索引时返回 null 以便回退 FFprobe / 固定间隔。
  Future<List<int>?> getKeyframeIndex({
    required BrowserItem item,
    int maxFrames = 300,
  }) async {
    if (!isEnabled ||
        item.sourceType != MediaSourceType.smb ||
        item.smbServerId == null ||
        item.smbServerId!.isEmpty) {
      return null;
    }
    final srv = SmbService.instance.getConfig(item.smbServerId!);
    if (srv == null) return null;
    await syncServerConfig(srv);

    final sessionKey = '${item.smbServerId}|${item.path}';
    try {
      final res = await _channel.invokeMapMethod<String, dynamic>(
        'getKeyframeIndex',
        {
          'sessionKey': sessionKey,
          'serverId': item.smbServerId!,
          'smbPath': item.path,
          'maxFrames': maxFrames,
        },
      );
      if (res == null || res['ok'] != true) {
        AppLogger.instance.log(
          'SMB2_AVIO',
          '容器关键帧索引未命中(${item.name}): reason=${res?['reason'] ?? '-'} err=${res?['error'] ?? '-'}',
        );
        return null;
      }
      final raw = res['timestampsMs'] as List<dynamic>?;
      if (raw == null || raw.length < 2) return null;
      final list = raw.map((e) => (e as num).toInt()).toList();
      final elapsedMs = (res['elapsedMs'] as num?)?.toInt() ?? 0;
      final rawCount = (res['rawCount'] as num?)?.toInt() ?? 0;
      AppLogger.instance.log(
        'SMB2_AVIO',
        '容器关键帧索引命中(${item.name}): raw=$rawCount, sampled=${list.length}, 耗时=${elapsedMs}ms',
      );
      return list;
    } catch (e) {
      AppLogger.instance.log('SMB2_AVIO', '调用 getKeyframeIndex 异常(${item.name}): $e');
      return null;
    }
  }

  Future<List<String>?> listSharesNative(SmbServerConfig cfg) async {
    if (!isFsEnabled) return null;
    await syncServerConfig(cfg);
    try {
      final res = await _channel.invokeMapMethod<String, dynamic>(
        'listShares',
        {'serverId': cfg.id},
      );
      if (res == null || res['ok'] != true) {
        AppLogger.instance.log(
          'SMB2_FS',
          'listShares 失败(${cfg.host}): err=${res?['error'] ?? '-'}，回退 dart_smb2',
        );
        return null;
      }
      final raw = res['shares'] as List<dynamic>? ?? const [];
      final list = raw
          .map((e) => e.toString())
          .where((n) => !n.endsWith(r'$'))
          .toList();
      final elapsed = (res['elapsedMs'] as num?)?.toInt() ?? 0;
      AppLogger.instance.log('SMB2_FS', 'listShares 成功(${cfg.host}): ${list.length} 个共享, ${elapsed}ms');
      return list;
    } catch (e) {
      AppLogger.instance.log('SMB2_FS', 'listShares 异常(${cfg.host}): $e，回退 dart_smb2');
      return null;
    }
  }

  Future<List<BrowserItem>?> listDirectoryNative(
    SmbServerConfig cfg,
    String relativePath,
  ) async {
    if (!isFsEnabled) return null;
    await syncServerConfig(cfg);
    try {
      final res = await _channel.invokeMapMethod<String, dynamic>(
        'listDirectory',
        {'serverId': cfg.id, 'relativePath': relativePath},
      );
      if (res == null || res['ok'] != true) {
        AppLogger.instance.log(
          'SMB2_FS',
          'listDirectory 失败(${cfg.host}/$relativePath): err=${res?['error'] ?? '-'}，回退 dart_smb2',
        );
        return null;
      }
      final raw = res['entries'] as List<dynamic>? ?? const [];
      final items = <BrowserItem>[];
      for (final e in raw) {
        if (e is! Map) continue;
        final name = e['name'] as String? ?? '';
        if (name.isEmpty || name == '.' || name == '..') continue;
        final isDir = e['isDirectory'] as bool? ?? false;
        final size = (e['size'] as num?)?.toInt() ?? 0;
        final modMs = (e['modifiedMs'] as num?)?.toInt() ?? 0;
        final childPath = relativePath.isEmpty ? name : '$relativePath/$name';
        final item = BrowserItem(
          name: name,
          path: childPath,
          isDirectory: isDir,
          size: size,
          modified: modMs > 0 ? DateTime.fromMillisecondsSinceEpoch(modMs) : null,
          sourceType: MediaSourceType.smb,
          smbServerId: cfg.id,
        );
        if (item.isVisibleInBrowser) {
          items.add(item);
        }
      }
      final elapsed = (res['elapsedMs'] as num?)?.toInt() ?? 0;
      AppLogger.instance.log('SMB2_FS', 'listDirectory 成功(${cfg.host}/$relativePath): ${items.length} 项, ${elapsed}ms');
      return items;
    } catch (e) {
      AppLogger.instance.log('SMB2_FS', 'listDirectory 异常(${cfg.host}/$relativePath): $e，回退 dart_smb2');
      return null;
    }
  }

  Future<bool> downloadToFileNative(
    SmbServerConfig cfg,
    String smbPath,
    String destPath, {
    void Function(int received, int total)? onProgress,
  }) async {
    if (!isFsEnabled) return false;
    await syncServerConfig(cfg);
    try {
      final res = await _channel.invokeMapMethod<String, dynamic>(
        'downloadToFile',
        {'serverId': cfg.id, 'smbPath': smbPath, 'destPath': destPath},
      );
      if (res == null || res['ok'] != true) {
        AppLogger.instance.log(
          'SMB2_FS',
          'downloadToFile 失败(${cfg.host}/$smbPath): err=${res?['error'] ?? '-'}，回退 dart_smb2',
        );
        return false;
      }
      final bytes = (res['bytes'] as num?)?.toInt() ?? 0;
      final total = (res['total'] as num?)?.toInt() ?? bytes;
      final elapsed = (res['elapsedMs'] as num?)?.toInt() ?? 0;
      onProgress?.call(bytes, total > 0 ? total : bytes);
      AppLogger.instance.log('SMB2_FS', 'downloadToFile 成功($smbPath): ${bytes}B, ${elapsed}ms');
      return true;
    } catch (e) {
      AppLogger.instance.log('SMB2_FS', 'downloadToFile 异常($smbPath): $e，回退 dart_smb2');
      return false;
    }
  }

  Future<void> cancelSession(BrowserItem item) async {
    if (!Platform.isAndroid || item.smbServerId == null) return;
    try {
      await _channel.invokeMethod('cancelSession', {
        'sessionKey': '${item.smbServerId}|${item.path}',
      });
    } catch (_) {}
  }

  Future<void> releaseSession(BrowserItem item) async {
    if (!Platform.isAndroid || item.smbServerId == null) return;
    try {
      await _channel.invokeMethod('releaseSession', {
        'sessionKey': '${item.smbServerId}|${item.path}',
      });
    } catch (_) {}
  }

  Future<void> clearDiskCache() async {
    if (!Platform.isAndroid) return;
    try {
      await _channel.invokeMethod('clearDiskCache');
      AppLogger.instance.log('SMB2_AVIO', '已清理磁盘二级关键帧缓存');
    } catch (_) {}
  }

  Future<String> getStatsJson() async {
    if (!Platform.isAndroid) return '{"available":false}';
    try {
      return await _channel.invokeMethod<String>('getStats') ?? '{"available":false}';
    } catch (_) {
      return '{"available":false}';
    }
  }
}
