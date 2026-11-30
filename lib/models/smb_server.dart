import 'dart:convert';

/// 远程网络存储协议类型。
enum ServerProtocol { smb, webdav }

/// 网络存储服务器配置（同时支持 SMB 3.0 与 WebDAV）。
///
/// - SMB 模式下：`share` 为共享名（可留空以在浏览器中列出顶级共享），`requireEncryption` 控制 SMB3 Seal 加密；
/// - WebDAV 模式下：`share` 作为根路径前缀（如 `/dav` 或 `/`），`useHttps` 与 `allowInsecureCert` 控制 HTTPS 连接。
class SmbServerConfig {
  final String id;
  final String name;
  final ServerProtocol protocol;
  final String host;
  final int port;
  final String share;
  final String username;
  final String password;
  final String domain;
  final bool requireEncryption;
  final bool useHttps;
  final bool allowInsecureCert;

  const SmbServerConfig({
    required this.id,
    required this.name,
    this.protocol = ServerProtocol.smb,
    required this.host,
    this.port = 445,
    required this.share,
    this.username = '',
    this.password = '',
    this.domain = '',
    this.requireEncryption = false,
    this.useHttps = false,
    this.allowInsecureCert = true,
  });

  bool get isWebDav => protocol == ServerProtocol.webdav;

  String get displayAddress {
    if (isWebDav) {
      final scheme = useHttps ? 'https' : 'http';
      final cleanBase = share.trim().replaceAll(RegExp(r'^/+|/+$'), '');
      final suffix = cleanBase.isEmpty ? '' : '/$cleanBase';
      return '$scheme://$host:$port$suffix';
    }
    return 'smb://$host:$port/${share.isEmpty ? '' : share}';
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'protocol': protocol.name,
        'host': host,
        'port': port,
        'share': share,
        'username': username,
        'password': password,
        'domain': domain,
        'requireEncryption': requireEncryption,
        'useHttps': useHttps,
        'allowInsecureCert': allowInsecureCert,
      };

  factory SmbServerConfig.fromJson(Map<String, dynamic> json) {
    final protoStr = json['protocol'] as String?;
    final proto = protoStr == 'webdav' ? ServerProtocol.webdav : ServerProtocol.smb;
    return SmbServerConfig(
      id: json['id'] as String,
      name: json['name'] as String,
      protocol: proto,
      host: json['host'] as String,
      port: (json['port'] as num?)?.toInt() ?? (proto == ServerProtocol.webdav ? 80 : 445),
      share: json['share'] as String? ?? '',
      username: json['username'] as String? ?? '',
      password: json['password'] as String? ?? '',
      domain: json['domain'] as String? ?? '',
      requireEncryption: json['requireEncryption'] as bool? ?? false,
      useHttps: json['useHttps'] as bool? ?? false,
      allowInsecureCert: json['allowInsecureCert'] as bool? ?? true,
    );
  }

  static String encodeList(List<SmbServerConfig> list) =>
      jsonEncode(list.map((e) => e.toJson()).toList());

  static List<SmbServerConfig> decodeList(String raw) {
    final decoded = jsonDecode(raw) as List<dynamic>;
    return decoded
        .map((e) => SmbServerConfig.fromJson(e as Map<String, dynamic>))
        .toList();
  }
}
