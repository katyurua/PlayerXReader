import '../models/smb_server.dart';

/// Single source of truth for active SMB server configurations.
/// Native libsmb2 config is synchronized through Smb2NativeConfigService.
class SmbConfigRegistry {
  SmbConfigRegistry._();
  static final SmbConfigRegistry instance = SmbConfigRegistry._();

  final Map<String, SmbServerConfig> _configs = {};

  void register(SmbServerConfig config) {
    if (!config.isWebDav) _configs[config.id] = config;
  }

  SmbServerConfig? get(String serverId) => _configs[serverId];

  void remove(String serverId) => _configs.remove(serverId);

  void clear() => _configs.clear();
}
