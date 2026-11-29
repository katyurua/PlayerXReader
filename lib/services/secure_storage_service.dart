import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import '../models/smb_server.dart';

/// 统一管理第 1 类「加密敏感数据」的安全存储服务（基于 Android Keystore）。
///
/// 当前用于持久化 SMB 服务器连接配置与登录凭据（主机、共享名、用户名、密码、域名），
/// 避免明文落盘，并与第 2 类文件缓存、第 3 类 SQLite 普通数据完全隔离。
class SecureStorageService {
  SecureStorageService._();
  static final SecureStorageService instance = SecureStorageService._();

  static const String _smbServersKey = 'saved_smb_servers_v1';
  static const FlutterSecureStorage _storage = FlutterSecureStorage();

  /// 读取已保存的 SMB 服务器列表；若尚未保存或解析失败则返回空列表。
  Future<List<SmbServerConfig>> loadSmbServers() async {
    try {
      final raw = await _storage.read(key: _smbServersKey);
      if (raw == null || raw.isEmpty) return [];
      return SmbServerConfig.decodeList(raw);
    } catch (_) {
      return [];
    }
  }

  /// 加密保存完整的 SMB 服务器列表。
  Future<void> saveSmbServers(List<SmbServerConfig> servers) async {
    await _storage.write(
      key: _smbServersKey,
      value: SmbServerConfig.encodeList(servers),
    );
  }
}
