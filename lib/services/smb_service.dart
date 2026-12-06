import 'dart:typed_data';

import 'package:flutter/services.dart';

import '../models/browser_item.dart';
import '../models/smb_server.dart';
import '../models/smb_settings.dart';

/// 统一基于 Android 原生 smbj 引擎的 SMB 客户端服务：
/// 所有共享枚举、目录列表、连接池与并发文件读写均通过原生 MethodChannel 执行。
class SmbService {
  SmbService._();
  static final SmbService instance = SmbService._();

  static const MethodChannel _channel = MethodChannel(
    'com.katyurua.playerxreader/native_smb',
  );

  final Map<String, SmbServerConfig> _configs = {};

  Future<Map<String, dynamic>> _toNativeConfigMap(SmbServerConfig config) async {
    final s = await SmbSettings.load();
    return {
      'id': config.id,
      'host': config.host,
      'port': config.port,
      'share': config.share,
      'username': config.username,
      'password': config.password,
      'domain': config.domain,
      'seal': config.requireEncryption || s.defaultSeal,
      'timeoutSec': s.timeoutSeconds,
      'workers': s.workers,
    };
  }

  Future<void> ensureConnected(SmbServerConfig config) async {
    _configs[config.id] = config;
    final cfgMap = await _toNativeConfigMap(config);
    await _channel.invokeMethod('connect', {'config': cfgMap});
  }

  void registerConfig(SmbServerConfig config) {
    final existed = _configs.containsKey(config.id);
    _configs[config.id] = config;
    if (!existed) {
      _toNativeConfigMap(config).then((m) {
        _channel.invokeMethod('syncSmbConfigs', {'configs': [m]}).catchError((_) {});
      });
    }
  }

  SmbServerConfig? getConfig(String serverId) => _configs[serverId];

  Future<List<String>> listShares(SmbServerConfig config) async {
    final cfgMap = await _toNativeConfigMap(config);
    final raw = await _channel.invokeListMethod<dynamic>(
      'listShares',
      {'config': cfgMap},
    );
    if (raw == null) return const [];
    return raw.map((e) => '$e').where((e) => e.isNotEmpty).toList();
  }

  Future<List<BrowserItem>> listDirectory(
    SmbServerConfig config,
    String relativePath,
  ) async {
    await ensureConnected(config);
    final rawList = await _channel.invokeListMethod<dynamic>(
      'listDirectory',
      {
        'serverId': config.id,
        'path': relativePath,
      },
    );
    if (rawList == null) return const [];
    final items = <BrowserItem>[];
    for (final raw in rawList) {
      if (raw is! Map) continue;
      final name = raw['name'] as String? ?? '';
      if (name.isEmpty || name == '.' || name == '..') continue;
      final isDir = raw['isDirectory'] as bool? ?? false;
      final size = (raw['size'] as num?)?.toInt() ?? 0;
      final modMs = (raw['modifiedMs'] as num?)?.toInt() ?? 0;
      final childPath =
          relativePath.isEmpty ? name : '$relativePath/$name';
      final item = BrowserItem(
        name: name,
        path: childPath,
        isDirectory: isDir,
        size: size,
        modified: modMs > 0 ? DateTime.fromMillisecondsSinceEpoch(modMs) : null,
        sourceType: MediaSourceType.smb,
        smbServerId: config.id,
      );
      if (item.isVisibleInBrowser) {
        items.add(item);
      }
    }
    return items;
  }

  Future<Uint8List> readFileRange(
    String serverId,
    String smbPath, {
    required int offset,
    required int length,
  }) async {
    if (length <= 0) return Uint8List(0);
    final res = await _channel.invokeMethod<Uint8List>(
      'readFileRange',
      {
        'serverId': serverId,
        'path': smbPath,
        'offset': offset,
        'length': length,
      },
    );
    return res ?? Uint8List(0);
  }

  Future<void> disconnect(String serverId) async {
    _configs.remove(serverId);
    await _channel.invokeMethod('disconnect', {'serverId': serverId});
  }

  Future<void> disconnectAll() async {
    _configs.clear();
    await _channel.invokeMethod('disconnect', {'serverId': ''});
  }
}
