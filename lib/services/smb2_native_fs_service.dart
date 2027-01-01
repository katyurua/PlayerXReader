import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';

import '../models/browser_item.dart';
import '../models/smb_server.dart';
import 'app_logger.dart';
import 'smb2_native_config_service.dart';
import 'smb_config_registry.dart';

/// Native SMB filesystem and random-access transport.
///
/// This service owns directory enumeration, downloads, SMB Range reads and
/// native ZIP member extraction. Video frame extraction is implemented in a
/// separate service; both services share only the native config registry and
/// JNI backend.
class Smb2NativeFsService {
  Smb2NativeFsService._();
  static final Smb2NativeFsService instance = Smb2NativeFsService._();

  static const MethodChannel _channel = MethodChannel(
    'com.katyurua.playerxreader/smb2_avio',
  );

  Future<void> _syncServer(String serverId) async {
    if (!Platform.isAndroid) return;
    final config = SmbConfigRegistry.instance.get(serverId);
    if (config != null) {
      await Smb2NativeConfigService.instance.syncServerConfig(config);
    }
  }

  Future<Uint8List?> readRange({
    required String serverId,
    required String smbPath,
    required int offset,
    required int length,
  }) async {
    if (!Platform.isAndroid || serverId.isEmpty || smbPath.isEmpty || offset < 0 ||
        length <= 0 || length > 4 * 1024 * 1024) {
      return null;
    }
    await _syncServer(serverId);
    try {
      final result = await _channel.invokeMapMethod<String, dynamic>(
        'readRange',
        {
          'serverId': serverId,
          'smbPath': smbPath,
          'offset': offset,
          'length': length,
        },
      );
      if (result == null || result['ok'] != true) return null;
      final bytes = result['bytes'] as Uint8List?;
      return bytes == null || bytes.isEmpty ? null : bytes;
    } catch (error) {
      AppLogger.instance.log('SMB2_RANGE', 'native Range read failed: $error');
      return null;
    }
  }

  Future<int?> openRangeFile({
    required String serverId,
    required String smbPath,
  }) async {
    if (!Platform.isAndroid || serverId.isEmpty || smbPath.isEmpty) return null;
    await _syncServer(serverId);
    try {
      final result = await _channel.invokeMapMethod<String, dynamic>(
        'openRangeFile',
        {'serverId': serverId, 'smbPath': smbPath},
      );
      if (result == null || result['ok'] != true) return null;
      return (result['fileSize'] as num?)?.toInt();
    } catch (error) {
      AppLogger.instance.log('SMB2_RANGE', 'open Range reader failed: $error');
      return null;
    }
  }

  Future<void> releaseRangeFile({
    required String serverId,
    required String smbPath,
  }) async {
    if (!Platform.isAndroid || serverId.isEmpty || smbPath.isEmpty) return;
    try {
      await _channel.invokeMethod('releaseRangeFile', {
        'serverId': serverId,
        'smbPath': smbPath,
      });
    } catch (error) {
      AppLogger.instance.log('SMB2_RANGE', 'release Range reader failed: $error');
    }
  }

  Future<Uint8List?> readZipEntry({
    required String serverId,
    required String smbPath,
    required int localHeaderOffset,
    required int compressedSize,
    required int uncompressedSize,
    required int compressionMethod,
  }) async {
    if (!Platform.isAndroid || serverId.isEmpty || smbPath.isEmpty || localHeaderOffset < 0 ||
        compressedSize < 0 || compressedSize > 64 * 1024 * 1024 ||
        uncompressedSize < 0 || uncompressedSize > 64 * 1024 * 1024 ||
        (compressionMethod != 0 && compressionMethod != 8)) {
      return null;
    }
    await _syncServer(serverId);
    try {
      final result = await _channel.invokeMapMethod<String, dynamic>(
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
      if (result == null || result['ok'] != true) return null;
      final bytes = result['bytes'] as Uint8List?;
      return bytes == null || bytes.isEmpty ? null : bytes;
    } catch (error) {
      AppLogger.instance.log('SMB2_RANGE', 'native ZIP member read failed: $error');
      return null;
    }
  }

  /// 原生读取 ZIP 成员 -> 原生流式解压 -> 解码时直接缩放 -> 仅返回 320p JPEG 缩略图。
  Future<Uint8List?> readZipEntryThumb({
    required String serverId,
    required String smbPath,
    required int localHeaderOffset,
    required int compressedSize,
    required int uncompressedSize,
    required int compressionMethod,
    int targetShortEdge = 320,
    int quality = 75,
  }) async {
    if (!Platform.isAndroid || serverId.isEmpty || smbPath.isEmpty || localHeaderOffset < 0 ||
        compressedSize < 0 || compressedSize > 64 * 1024 * 1024 ||
        uncompressedSize < 0 || uncompressedSize > 64 * 1024 * 1024 ||
        (compressionMethod != 0 && compressionMethod != 8)) {
      return null;
    }
    await _syncServer(serverId);
    try {
      final result = await _channel.invokeMapMethod<String, dynamic>(
        'readZipEntryThumb',
        {
          'serverId': serverId,
          'smbPath': smbPath,
          'localHeaderOffset': localHeaderOffset,
          'compressedSize': compressedSize,
          'uncompressedSize': uncompressedSize,
          'compressionMethod': compressionMethod,
          'targetShortEdge': targetShortEdge,
          'quality': quality,
        },
      );
      if (result == null || result['ok'] != true) return null;
      final bytes = result['bytes'] as Uint8List?;
      return bytes == null || bytes.isEmpty ? null : bytes;
    } catch (error) {
      AppLogger.instance.log('SMB2_RANGE', 'native ZIP thumb failed: $error');
      return null;
    }
  }

  Future<bool> registerZipSource({
    required String token,
    required String serverId,
    required String smbPath,
    required List<Map<String, dynamic>> entries,
  }) async {
    if (!Platform.isAndroid || token.isEmpty || entries.isEmpty) return false;
    await _syncServer(serverId);
    try {
      final result = await _channel.invokeMapMethod<String, dynamic>(
        'registerNativeZipSource',
        {
          'token': token,
          'serverId': serverId,
          'smbPath': smbPath,
          'entries': entries,
        },
      );
      final ok = result?['ok'] == true;
      AppLogger.instance.log('SMB2_RANGE', 'register ZIP source token=$token pages=${entries.length} ok=$ok');
      return ok;
    } catch (error) {
      AppLogger.instance.log('SMB2_RANGE', 'register ZIP source failed: $error');
      return false;
    }
  }

  Future<void> unregisterZipSource(String token) async {
    if (!Platform.isAndroid || token.isEmpty) return;
    try {
      await _channel.invokeMethod('unregisterNativeZipSource', {'token': token});
    } catch (e) {
      AppLogger.instance.log('SMB2_NATIVE_FS_SERVICE', '捕获异常(L206): $e');
    }
  }

  Future<List<String>?> listShares(SmbServerConfig config) async {
    if (!Platform.isAndroid) return null;
    await Smb2NativeConfigService.instance.syncServerConfig(config);
    try {
      final result = await _channel.invokeMapMethod<String, dynamic>(
        'listShares',
        {'serverId': config.id},
      );
      if (result == null || result['ok'] != true) {
        AppLogger.instance.log(
          'SMB2_FS',
          'listShares failed (${config.host}): ${result?['error'] ?? '-'}',
        );
        return null;
      }
      final raw = result['shares'] as List<dynamic>? ?? const [];
      final shares = raw
          .map((value) => value.toString())
          .where((name) => !name.endsWith(r'$'))
          .toList(growable: false);
      final elapsed = (result['elapsedMs'] as num?)?.toInt() ?? 0;
      AppLogger.instance.log('SMB2_FS', 'listShares success (${config.host}): ${shares.length}, ${elapsed}ms');
      return shares;
    } catch (error) {
      AppLogger.instance.log('SMB2_FS', 'listShares exception (${config.host}): $error');
      return null;
    }
  }

  Future<List<BrowserItem>?> listDirectory(
    SmbServerConfig config,
    String relativePath,
  ) async {
    if (!Platform.isAndroid) return null;
    await Smb2NativeConfigService.instance.syncServerConfig(config);
    try {
      final result = await _channel.invokeMapMethod<String, dynamic>(
        'listDirectory',
        {'serverId': config.id, 'relativePath': relativePath},
      );
      if (result == null || result['ok'] != true) {
        AppLogger.instance.log(
          'SMB2_FS',
          'listDirectory failed (${config.host}/$relativePath): ${result?['error'] ?? '-'}',
        );
        return null;
      }
      final raw = result['entries'] as List<dynamic>? ?? const [];
      final items = <BrowserItem>[];
      for (final entry in raw) {
        if (entry is! Map) continue;
        final name = entry['name'] as String? ?? '';
        if (name.isEmpty || name == '.' || name == '..') continue;
        final isDirectory = entry['isDirectory'] as bool? ?? false;
        final size = (entry['size'] as num?)?.toInt() ?? 0;
        final modifiedMs = (entry['modifiedMs'] as num?)?.toInt() ?? 0;
        final childPath = relativePath.isEmpty ? name : '$relativePath/$name';
        final item = BrowserItem(
          name: name,
          path: childPath,
          isDirectory: isDirectory,
          size: size,
          modified: modifiedMs > 0
              ? DateTime.fromMillisecondsSinceEpoch(modifiedMs)
              : null,
          sourceType: MediaSourceType.smb,
          smbServerId: config.id,
        );
        if (item.isVisibleInBrowser) items.add(item);
      }
      final elapsed = (result['elapsedMs'] as num?)?.toInt() ?? 0;
      AppLogger.instance.log('SMB2_FS', 'listDirectory success (${config.host}/$relativePath): ${items.length}, ${elapsed}ms');
      return items;
    } catch (error) {
      AppLogger.instance.log('SMB2_FS', 'listDirectory exception (${config.host}/$relativePath): $error');
      return null;
    }
  }

  Future<bool> downloadToFile(
    SmbServerConfig config,
    String smbPath,
    String destPath, {
    void Function(int received, int total)? onProgress,
  }) async {
    if (!Platform.isAndroid) return false;
    await Smb2NativeConfigService.instance.syncServerConfig(config);
    try {
      final result = await _channel.invokeMapMethod<String, dynamic>(
        'downloadToFile',
        {'serverId': config.id, 'smbPath': smbPath, 'destPath': destPath},
      );
      if (result == null || result['ok'] != true) {
        AppLogger.instance.log(
          'SMB2_FS',
          'download failed (${config.host}/$smbPath): ${result?['error'] ?? '-'}',
        );
        return false;
      }
      final bytes = (result['bytes'] as num?)?.toInt() ?? 0;
      final total = (result['total'] as num?)?.toInt() ?? bytes;
      final elapsed = (result['elapsedMs'] as num?)?.toInt() ?? 0;
      onProgress?.call(bytes, total > 0 ? total : bytes);
      AppLogger.instance.log('SMB2_FS', 'download success ($smbPath): ${bytes}B, ${elapsed}ms');
      return true;
    } catch (error) {
      AppLogger.instance.log('SMB2_FS', 'download exception ($smbPath): $error');
      return false;
    }
  }
}
