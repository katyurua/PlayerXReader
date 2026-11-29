import 'dart:convert';

class SmbServerConfig {
  final String id;
  final String name;
  final String host;
  final int port;
  final String share;
  final String username;
  final String password;
  final String domain;
  final bool requireEncryption;

  const SmbServerConfig({
    required this.id,
    required this.name,
    required this.host,
    this.port = 445,
    required this.share,
    this.username = '',
    this.password = '',
    this.domain = '',
    this.requireEncryption = false,
  });

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'host': host,
        'port': port,
        'share': share,
        'username': username,
        'password': password,
        'domain': domain,
        'requireEncryption': requireEncryption,
      };

  factory SmbServerConfig.fromJson(Map<String, dynamic> json) {
    return SmbServerConfig(
      id: json['id'] as String,
      name: json['name'] as String,
      host: json['host'] as String,
      port: (json['port'] as num?)?.toInt() ?? 445,
      share: json['share'] as String? ?? '',
      username: json['username'] as String? ?? '',
      password: json['password'] as String? ?? '',
      domain: json['domain'] as String? ?? '',
      requireEncryption: json['requireEncryption'] as bool? ?? false,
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
