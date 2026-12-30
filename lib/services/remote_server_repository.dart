import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import '../models/browser_item.dart';
import '../models/smb_server.dart';
import 'secure_storage_service.dart';
import 'smb_service.dart';
import 'smb2_avio_service.dart';
import 'smb2_native_fs_service.dart';
import 'webdav_service.dart';

/// 统一管理远程网络存储（SMB / WebDAV）配置解析、连接准备与文件读取的仓库层。
///
/// 将底层协议分发逻辑从 UI 页面和业务读取器中解耦，避免多处重复判断协议分支。
class RemoteServerRepository {
  RemoteServerRepository._();

  static final RemoteServerRepository instance = RemoteServerRepository._();

  Future<List<SmbServerConfig>> loadServers() {
    return SecureStorageService.instance.loadSmbServers();
  }

  Future<void> saveServers(List<SmbServerConfig> servers) {
    return SecureStorageService.instance.saveSmbServers(servers);
  }

  /// 根据保存的 serverId（可能是 `baseId` 或 `baseId_share`）查找并还原配置。
  Future<SmbServerConfig?> resolveServer(
    String? storedServerId,
    String? share,
  ) async {
    if (storedServerId == null || storedServerId.isEmpty) return null;
    final servers = await loadServers();
    SmbServerConfig? matched;
    for (final s in servers) {
      if (s.id == storedServerId ||
          (share != null &&
              share.isNotEmpty &&
              storedServerId == '${s.id}_$share') ||
          storedServerId.startsWith('${s.id}_')) {
        matched = s;
        break;
      }
    }
    if (matched == null) return null;
    if (share != null && share.isNotEmpty && matched.share != share) {
      return SmbServerConfig(
        id: '${matched.id}_$share',
        name: matched.name,
        protocol: matched.protocol,
        host: matched.host,
        port: matched.port,
        share: share,
        username: matched.username,
        password: matched.password,
        domain: matched.domain,
        requireEncryption: matched.requireEncryption,
        useHttps: matched.useHttps,
        allowInsecureCert: matched.allowInsecureCert,
      );
    }
    return matched;
  }

  /// 在打开目录或媒体前注册/准备对应协议客户端。
  void prepareForUse(SmbServerConfig server) {
    if (server.isWebDav) {
      WebDavService.instance.registerConfig(server);
    } else {
      SmbService.instance.registerConfig(server);
    }
  }

  /// 释放指定服务器在所有协议服务中的连接与配置缓存。
  Future<void> disposeServer(String serverId) async {
    await SmbService.instance.disconnect(serverId);
    WebDavService.instance.disposeServer(serverId);
  }

  /// 列出远程目录内容（自动适配 WebDAV、SMB 共享根列表及 SMB 子目录）。
  Future<List<BrowserItem>> listDirectory(
    SmbServerConfig server,
    String relativePath,
  ) async {
    prepareForUse(server);
    if (server.isWebDav) {
      return WebDavService.instance.listDirectory(server, relativePath);
    }
    if (server.share.isEmpty) {
      final shares = await SmbService.instance.listShares(server);
      return shares
          .map(
            (s) => BrowserItem(
              name: s,
              path: s,
              isDirectory: true,
              size: 0,
              sourceType: MediaSourceType.smb,
              smbServerId: '${server.id}_$s',
            ),
          )
          .toList();
    }
    return SmbService.instance.listDirectory(server, relativePath);
  }

  /// 按字节范围读取远程文件（供流式压缩包读取等使用）。
  Future<Uint8List> readRemoteRange(
    BrowserItem item, {
    required int offset,
    required int length,
  }) async {
    if (item.sourceType == MediaSourceType.webdav) {
      final cfg = WebDavService.instance.getConfig(item.requireServerId());
      if (cfg == null) throw StateError('WebDAV not connected');
      return WebDavService.instance.readRange(
        cfg,
        item.path,
        offset: offset,
        length: length,
      );
    }
    final bytes = await Smb2NativeFsService.instance.readRange(
      serverId: item.requireServerId(),
      smbPath: item.path,
      offset: offset,
      length: length,
    );
    if (bytes == null || bytes.isEmpty) {
      throw StateError('Native libsmb2 range read failed: ${item.path}');
    }
    return bytes;
  }


  /// 完整读取中小体积文件（如外挂 `cover.jpg` 封面图），受 `maxBytes` 上限保护。
  Future<Uint8List?> readFileBytes(
    BrowserItem item, {
    int maxBytes = 12 * 1024 * 1024,
  }) async {
    if (item.sourceType == MediaSourceType.local) {
      final f = File(item.path);
      if (!await f.exists()) return null;
      final len = await f.length();
      if (len <= 0 || len > maxBytes) return null;
      return f.readAsBytes();
    }
    if (item.size <= 0 || item.size > maxBytes) return null;
    final builder = BytesBuilder(copy: false);
    int offset = 0;
    const chunkSize = 512 * 1024;
    while (offset < item.size) {
      final toRead = min(chunkSize, item.size - offset);
      final part = await readRemoteRange(
        item,
        offset: offset,
        length: toRead,
      );
      if (part.isEmpty) break;
      builder.add(part);
      offset += part.length;
    }
    final bytes = builder.takeBytes();
    return bytes.isEmpty ? null : bytes;
  }

  /// 获取已注册服务器配置的共享名/基础路径。
  String? getShareOrBasePath(MediaSourceType sourceType, String? serverId) {
    if (serverId == null) return null;
    if (sourceType == MediaSourceType.webdav) {
      return WebDavService.instance.getConfig(serverId)?.share;
    }
    if (sourceType == MediaSourceType.smb) {
      return SmbService.instance.getConfig(serverId)?.share;
    }
    return null;
  }
}
