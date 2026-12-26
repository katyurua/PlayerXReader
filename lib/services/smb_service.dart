import 'package:dart_smb2/dart_smb2.dart';
import '../models/browser_item.dart';
import '../models/smb_server.dart';
import '../models/smb_settings.dart';
import 'smb2_avio_service.dart';

class SmbService {
  SmbService._();
  static final SmbService instance = SmbService._();

  final Map<String, Smb2Pool> _pools = {};
  final Map<String, SmbServerConfig> _configs = {};

  Future<Smb2Pool> getPool(SmbServerConfig config) async {
    _configs[config.id] = config;
    // Keep the native backend credentials/config in sync even when Phase 1
    // directory browsing is disabled and the Dart SMB client is used as fallback.
    await Smb2AvioService.instance.syncServerConfig(config);
    final existing = _pools[config.id];
    if (existing != null) return existing;

    final smbSettings = await SmbSettings.load();
    final hostWithPort =
        config.port == 445 ? config.host : '${config.host}:${config.port}';
    final pool = await Smb2Pool.connect(
      host: hostWithPort,
      share: config.share,
      user: config.username.isEmpty ? 'guest' : config.username,
      password: config.password,
      domain: config.domain.isEmpty ? null : config.domain,
      seal: config.requireEncryption || smbSettings.defaultSeal,
      workers: smbSettings.workers,
      timeout: Duration(seconds: smbSettings.timeoutSeconds),
    );
    _pools[config.id] = pool;
    _configs[config.id] = config;
    return pool;
  }

  Smb2Pool? getCachedPool(String serverId) => _pools[serverId];
  SmbServerConfig? getConfig(String serverId) => _configs[serverId];

  Future<List<String>> listShares(SmbServerConfig config) async {
    _configs[config.id] = config;
    final nativeShares = await Smb2AvioService.instance.listSharesNative(config);
    if (nativeShares != null) return nativeShares;
    final hostWithPort =
        config.port == 445 ? config.host : '${config.host}:${config.port}';
    final shares = await Smb2Pool.listSharesOn(
      host: hostWithPort,
      user: config.username.isEmpty ? 'guest' : config.username,
      password: config.password,
      domain: config.domain.isEmpty ? null : config.domain,
    );
    return shares
        .where((s) => !s.name.endsWith(r'$'))
        .map((s) => s.name)
        .toList();
  }

  Future<List<BrowserItem>> listDirectory(
    SmbServerConfig config,
    String relativePath,
  ) async {
    _configs[config.id] = config;
    final nativeItems =
        await Smb2AvioService.instance.listDirectoryNative(config, relativePath);
    if (nativeItems != null) return nativeItems;
    final pool = await getPool(config);
    final entries = await pool.listDirectory(relativePath);
    final items = <BrowserItem>[];
    for (final entry in entries) {
      if (entry.name == '.' || entry.name == '..') continue;
      final childPath =
          relativePath.isEmpty ? entry.name : '$relativePath/${entry.name}';
      final item = BrowserItem(
        name: entry.name,
        path: childPath,
        isDirectory: entry.isDirectory,
        size: entry.size,
        modified: entry.stat.modified,
        sourceType: MediaSourceType.smb,
        smbServerId: config.id,
      );
      if (item.isVisibleInBrowser) {
        items.add(item);
      }
    }
    return items;
  }

  Future<void> downloadToFile(
    String serverId,
    String smbPath,
    String destPath, {
    void Function(int received, int total)? onProgress,
  }) async {
    final cfg = _configs[serverId];
    if (cfg != null) {
      final ok = await Smb2AvioService.instance.downloadToFileNative(
        cfg,
        smbPath,
        destPath,
        onProgress: onProgress,
      );
      if (ok) return;
    }
    final pool = _pools[serverId] ?? (cfg != null ? await getPool(cfg) : null);
    if (pool == null) throw StateError('SMB not connected');
    await pool.downloadToFile(smbPath, destPath, onProgress: onProgress);
  }

  Future<void> disconnect(String serverId) async {
    final pool = _pools.remove(serverId);
    _configs.remove(serverId);
    if (pool != null) {
      await pool.disconnect();
    }
  }

  Future<void> disconnectAll() async {
    final pools = _pools.values.toList();
    _pools.clear();
    _configs.clear();
    for (final pool in pools) {
      await pool.disconnect();
    }
  }
}
