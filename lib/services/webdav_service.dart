import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';
import '../models/browser_item.dart';
import '../models/smb_server.dart';

/// WebDAV 客户端服务（基于 `dart:io` `HttpClient`）。
///
/// 支持：
/// - HTTP / HTTPS（可选允许自签名证书）
/// - Basic 认证（自动附带 Authorization 头，兼容大多数 NAS / Alist / Nextcloud）
/// - PROPFIND Depth:1 目录列表与 XML 命名空间无关解析
/// - HTTP Range 分块读取（供本地代理、缩略图、漫画流式读取复用）
class WebDavService {
  WebDavService._();
  static final WebDavService instance = WebDavService._();

  final Map<String, SmbServerConfig> _configs = {};
  final Map<String, HttpClient> _clients = {};

  void registerConfig(SmbServerConfig config) {
    _configs[config.id] = config;
  }

  SmbServerConfig? getConfig(String serverId) => _configs[serverId];

  HttpClient _getClient(SmbServerConfig config) {
    return _clients.putIfAbsent(config.id, () {
      final client = HttpClient();
      client.connectionTimeout = const Duration(seconds: 12);
      client.idleTimeout = const Duration(seconds: 30);
      if (config.allowInsecureCert) {
        client.badCertificateCallback = (cert, host, port) => true;
      }
      return client;
    });
  }

  Uri _buildUri(SmbServerConfig config, String relativePath, {bool isDir = false}) {
    final baseClean = config.share.trim().replaceAll(RegExp(r'^/+|/+$'), '');
    final relClean = relativePath.trim().replaceAll(RegExp(r'^/+|/+$'), '');
    final segments = <String>[
      if (baseClean.isNotEmpty) ...baseClean.split('/').where((s) => s.isNotEmpty),
      if (relClean.isNotEmpty) ...relClean.split('/').where((s) => s.isNotEmpty),
    ];
    var pathStr = '/${segments.map(Uri.encodeComponent).join('/')}';
    if (isDir && !pathStr.endsWith('/')) {
      pathStr = '$pathStr/';
    }
    return Uri(
      scheme: config.useHttps ? 'https' : 'http',
      host: config.host,
      port: config.port,
      path: pathStr,
    );
  }

  void _applyAuth(HttpClientRequest req, SmbServerConfig config) {
    if (config.username.isNotEmpty || config.password.isNotEmpty) {
      final token = base64Encode(utf8.encode('${config.username}:${config.password}'));
      req.headers.set(HttpHeaders.authorizationHeader, 'Basic $token');
    }
  }

  /// 列出 WebDAV 指定相对目录下的文件与子目录。
  Future<List<BrowserItem>> listDirectory(
    SmbServerConfig config,
    String relativePath,
  ) async {
    registerConfig(config);
    final client = _getClient(config);
    final uri = _buildUri(config, relativePath, isDir: true);

    final req = await client.openUrl('PROPFIND', uri);
    _applyAuth(req, config);
    req.headers.set('Depth', '1');
    req.headers.set(HttpHeaders.contentTypeHeader, 'application/xml; charset=utf-8');
    req.write(
      '<?xml version="1.0" encoding="utf-8"?>'
      '<d:propfind xmlns:d="DAV:"><d:prop>'
      '<d:displayname/><d:getcontentlength/><d:getlastmodified/><d:resourcetype/>'
      '</d:prop></d:propfind>',
    );
    final res = await req.close();
    final body = await utf8.decodeStream(res);
    if (res.statusCode < 200 || res.statusCode >= 300) {
      throw HttpException('WebDAV PROPFIND 失败: HTTP ${res.statusCode}', uri: uri);
    }

    final serverId = config.id;
    final reqPath = uri.path;
    if (body.length > 64 * 1024) {
      return Isolate.run(() => _parsePropfindXmlStatic(serverId, relativePath, reqPath, body));
    }
    return _parsePropfindXmlStatic(serverId, relativePath, reqPath, body);
  }

  static final _respRegex = RegExp(
    r'<(?:[A-Za-z0-9_-]+:)?response\b[^>]*>(.*?)</(?:[A-Za-z0-9_-]+:)?response>',
    caseSensitive: false,
    dotAll: true,
  );
  static final _hrefRegex = RegExp(
    r'<(?:[A-Za-z0-9_-]+:)?href\b[^>]*>(.*?)</(?:[A-Za-z0-9_-]+:)?href>',
    caseSensitive: false,
    dotAll: true,
  );
  static final _lenRegex = RegExp(
    r'<(?:[A-Za-z0-9_-]+:)?getcontentlength\b[^>]*>(\d+)</(?:[A-Za-z0-9_-]+:)?getcontentlength>',
    caseSensitive: false,
  );
  static final _modRegex = RegExp(
    r'<(?:[A-Za-z0-9_-]+:)?getlastmodified\b[^>]*>(.*?)</(?:[A-Za-z0-9_-]+:)?getlastmodified>',
    caseSensitive: false,
    dotAll: true,
  );
  static final _colRegex = RegExp(
    r'<(?:[A-Za-z0-9_-]+:)?collection\b',
    caseSensitive: false,
  );

  static List<BrowserItem> _parsePropfindXmlStatic(
    String serverId,
    String relativePath,
    String requestUriPath,
    String xml,
  ) {
    final normReqPath = _normalizeUrlPathStatic(requestUriPath);

    final items = <BrowserItem>[];
    for (final m in _respRegex.allMatches(xml)) {
      final block = m.group(1) ?? '';
      final hrefRaw = _hrefRegex.firstMatch(block)?.group(1)?.trim();
      if (hrefRaw == null || hrefRaw.isEmpty) continue;

      String decodedHrefPath;
      try {
        final parsed = Uri.parse(hrefRaw);
        decodedHrefPath = Uri.decodeFull(parsed.path);
      } catch (_) {
        decodedHrefPath = Uri.decodeFull(hrefRaw);
      }
      final normHref = _normalizeUrlPathStatic(decodedHrefPath);
      if (normHref == normReqPath) continue; // 跳过当前目录自身

      final trimmed = normHref.replaceAll(RegExp(r'/+$'), '');
      if (trimmed.isEmpty) continue;
      final name = trimmed.split('/').last;
      if (name.isEmpty || name == '.' || name == '..') continue;

      final isDir = _colRegex.hasMatch(block) || decodedHrefPath.endsWith('/');
      final size = isDir
          ? 0
          : (int.tryParse(_lenRegex.firstMatch(block)?.group(1) ?? '') ?? 0);

      DateTime? modified;
      final modStr = _modRegex.firstMatch(block)?.group(1)?.trim();
      if (modStr != null && modStr.isNotEmpty) {
        try {
          modified = HttpDate.parse(modStr);
        } catch (_) {
          modified = DateTime.tryParse(modStr);
        }
      }

      final childPath =
          relativePath.isEmpty ? name : '$relativePath/$name';
      final item = BrowserItem(
        name: name,
        path: childPath,
        isDirectory: isDir,
        size: size,
        modified: modified,
        sourceType: MediaSourceType.webdav,
        smbServerId: serverId,
      );
      if (item.isVisibleInBrowser) {
        items.add(item);
      }
    }
    return items;
  }

  static String _normalizeUrlPathStatic(String rawPath) {
    String decoded;
    try {
      decoded = Uri.decodeFull(rawPath);
    } catch (_) {
      decoded = rawPath;
    }
    final clean = decoded.replaceAll(RegExp(r'/+$'), '');
    return clean.isEmpty ? '/' : clean;
  }

  /// 通过 HTTP Range 请求按指定字节偏移和长度读取 WebDAV 文件内容。
  Future<Uint8List> readRange(
    SmbServerConfig config,
    String relativePath, {
    required int offset,
    required int length,
  }) async {
    if (length <= 0) return Uint8List(0);
    registerConfig(config);
    final client = _getClient(config);
    final uri = _buildUri(config, relativePath, isDir: false);
    final req = await client.getUrl(uri);
    _applyAuth(req, config);
    req.headers.set(HttpHeaders.rangeHeader, 'bytes=$offset-${offset + length - 1}');
    final res = await req.close();
    if (res.statusCode != HttpStatus.partialContent &&
        res.statusCode != HttpStatus.ok) {
      await res.drain<void>();
      throw HttpException('WebDAV Range 读取失败: HTTP ${res.statusCode}', uri: uri);
    }
    final builder = BytesBuilder(copy: false);
    final isFullOk = res.statusCode == HttpStatus.ok;
    final targetNeed = isFullOk ? (offset + length) : length;
    int received = 0;
    await for (final chunk in res) {
      builder.add(chunk);
      received += chunk.length;
      if (received >= targetNeed) break;
    }
    final bytes = builder.takeBytes();
    if (isFullOk && bytes.length > offset) {
      final end = (offset + length).clamp(0, bytes.length);
      return Uint8List.sublistView(bytes, offset, end);
    }
    return bytes;
  }

  void disposeServer(String serverId) {
    _configs.remove(serverId);
    _clients.remove(serverId)?.close(force: true);
  }
}
