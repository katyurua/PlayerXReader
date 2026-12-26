import 'dart:async';

import '../models/browser_item.dart';
import '../models/smb_server.dart';
import 'smb2_native_config_service.dart';
import 'smb2_native_fs_service.dart';
import 'smb_config_registry.dart';

/// SMB façade. All SMB transport and filesystem operations are performed by
/// the Android JNI libsmb2 backend; Dart only owns configuration and models.
class SmbService {
  SmbService._();
  static final SmbService instance = SmbService._();

  final SmbConfigRegistry _registry = SmbConfigRegistry.instance;

  void registerConfig(SmbServerConfig config) {
    _registry.register(config);
    // Native configs are idempotently upserted by the C++ engine.
    unawaited(Smb2NativeConfigService.instance.syncServerConfig(config));
  }

  SmbServerConfig? getConfig(String serverId) => _registry.get(serverId);

  Future<List<String>> listShares(SmbServerConfig config) async {
    registerConfig(config);
    final shares = await Smb2NativeFsService.instance.listShares(config);
    if (shares == null) {
      throw StateError('Native libsmb2 listShares failed for ${config.host}');
    }
    return shares;
  }

  Future<List<BrowserItem>> listDirectory(
    SmbServerConfig config,
    String relativePath,
  ) async {
    registerConfig(config);
    final items = await Smb2NativeFsService.instance.listDirectory(
      config,
      relativePath,
    );
    if (items == null) {
      throw StateError(
        'Native libsmb2 listDirectory failed for ${config.host}/$relativePath',
      );
    }
    return items;
  }

  Future<void> downloadToFile(
    String serverId,
    String smbPath,
    String destPath, {
    void Function(int received, int total)? onProgress,
  }) async {
    final config = _registry.get(serverId);
    if (config == null) throw StateError('SMB server config not registered: $serverId');
    final ok = await Smb2NativeFsService.instance.downloadToFile(
      config,
      smbPath,
      destPath,
      onProgress: onProgress,
    );
    if (!ok) throw StateError('Native libsmb2 download failed: $smbPath');
  }

  Future<void> disconnect(String serverId) async {
    _registry.remove(serverId);
    await Smb2NativeConfigService.instance.removeServerConfig(serverId);
  }

  Future<void> disconnectAll() async {
    _registry.clear();
    await Smb2NativeConfigService.instance.clearServerConfigs();
  }
}
