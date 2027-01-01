import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';
import 'package:flutter/services.dart';
import '../models/smb_server.dart';
import 'app_logger.dart';
import 'isolate_http_proxy.dart';
import 'smb2_avio_service.dart';
import 'smb2_native_fs_service.dart';
import 'smb2_native_config_service.dart';
import 'smb_service.dart';
import 'streaming_zip_reader.dart';
import 'webdav_service.dart';
import 'thumbnail_service.dart';

part 'smb_stream_proxy_http.dart';

class SmbStreamProxy {
  SmbStreamProxy._();
  static final SmbStreamProxy instance = SmbStreamProxy._();

  HttpServer? _server;
  int get port => _server?.port ?? 0;

  static const MethodChannel _nativeProxyChannel = MethodChannel(
    'com.katyurua.playerxreader/native_proxy',
  );
  final IsolateHttpProxy _isolateProxy = IsolateHttpProxy();
  int _nativeProxyPort = 0;

  int get activePort => _nativeProxyPort > 0
      ? _nativeProxyPort
      : (_isolateProxy.port > 0 ? _isolateProxy.port : port);
  int _playbackGeneration = 0;
  final Map<String, ({String serverId, String smbPath})> _nativeRangeFiles = {};

  void cancelPlaybackStreams() {
    _playbackGeneration++;
    final files = _nativeRangeFiles.values.toList(growable: false);
    _nativeRangeFiles.clear();
    for (final file in files) {
      unawaited(Smb2NativeFsService.instance.releaseRangeFile(
        serverId: file.serverId,
        smbPath: file.smbPath,
      ));
    }
    AppLogger.instance.log('PROXY', '已终止活跃播放流与预读任务 (gen=$_playbackGeneration, nativeReadersReleased=${files.length})');
  }

  Future<void> start() async {
    if (_server != null) return;
    _nativeProxyChannel.setMethodCallHandler((call) async {
      if (call.method == 'fetchProxyPayload') {
        final args = Map<String, dynamic>.from(call.arguments as Map);
        return await _handleExternalFetch(args);
      }
      return null;
    });
    await reloadSettings();
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server!.listen(_handleRequest, onError: (_) {});
  }

  Future<void> reloadSettings() async {
    await _syncIsolationProxy();
    await Smb2NativeConfigService.instance.reloadSettings();
    await Smb2AvioService.instance.reloadSettings();
  }

  Future<void> _syncIsolationProxy() async {
    if (Platform.isAndroid) {
      _isolateProxy.stop();
      try {
        final p = await _nativeProxyChannel.invokeMethod<int>('startProxy');
        _nativeProxyPort = p ?? 0;
      } catch (e) {
        _nativeProxyPort = 0;
        AppLogger.instance.log('PROXY', 'native HTTP proxy unavailable; use isolate bridge: $e');
      }
    }
    if (_nativeProxyPort <= 0) {
      await _isolateProxy.ensureStarted(onFetch: _handleExternalFetch);
    }
  }

  int get estimatedCacheBytes => 0;

  void clearVideoCache() {
    // SMB block cache and prefetch are owned by the native RangeReaderManager.
  }

  final Map<String, ComicPageSource> _comicSources = {};

  void registerComicSource(String token, ComicPageSource source) {
    _comicSources[token] = source;
  }

  void unregisterComicSource(String token) {
    _comicSources.remove(token);
    unawaited(Smb2NativeFsService.instance.unregisterZipSource(token));
  }

  String buildComicViewUrl({
    required String token,
    required int startPage,
    required int dividerPx,
  }) {
    final enc = Uri.encodeComponent(token);
    return 'http://127.0.0.1:$activePort/comic_view?token=$enc&start=$startPage&div=$dividerPx';
  }

  String buildUrl({
    required String serverId,
    required String smbPath,
    required int size,
    bool isThumbnail = false,
    bool isPreview = false,
    bool isWebDav = false,
  }) {
    final encodedPath = Uri.encodeComponent(smbPath);
    final encodedId = Uri.encodeComponent(serverId);
    final thumbParam = isThumbnail ? '&thumb=1' : '';
    final previewParam = isPreview ? '&preview=1' : '';
    final protoParam = isWebDav ? '&proto=webdav' : '';
    final nativeSmb = !isWebDav && Platform.isAndroid && _nativeProxyPort > 0;
    final nativeSmbParam = nativeSmb ? '&nativeSmb=1' : '';
    if (nativeSmb) {
      final cfg = SmbService.instance.getConfig(serverId);
      if (cfg != null) unawaited(Smb2NativeConfigService.instance.syncServerConfig(cfg));
      if (!isThumbnail && !isPreview) {
        _nativeRangeFiles['$serverId\u0000$smbPath'] = (
          serverId: serverId,
          smbPath: smbPath,
        );
      }
    }
    if (isWebDav && _nativeProxyPort > 0 && Platform.isAndroid) {
      final cfg = WebDavService.instance.getConfig(serverId);
      if (cfg != null) {
        unawaited(_nativeProxyChannel.invokeMethod('syncWebDavConfigs', {
          'configs': [
            {
              'id': serverId,
              'baseUrl': cfg.displayAddress,
              'username': cfg.username,
              'password': cfg.password,
              'allowInsecure': cfg.allowInsecureCert,
            }
          ],
        }).catchError((_) {}));
      }
    }
    return 'http://127.0.0.1:$activePort/stream?serverId=$encodedId&path=$encodedPath&size=$size$thumbParam$previewParam$protoParam$nativeSmbParam';
  }

  /// SMB uses the native C++ RangeReader cache directly. WebDAV continues to
  /// use its own HTTP client. No duplicate Dart SMB block cache is maintained.
  Future<Uint8List> _readSlice(
    String serverId,
    String smbPath,
    int offset,
    int length,
    int totalSize, {
    SmbServerConfig? webDavConfig,
  }) async {
    if (offset < 0 || length <= 0 || offset >= totalSize) return Uint8List(0);
    final boundedLength = min(length, totalSize - offset);
    if (webDavConfig != null) {
      return WebDavService.instance.readRange(
        webDavConfig,
        smbPath,
        offset: offset,
        length: boundedLength,
      );
    }

    const maxNativeRequest = 4 * 1024 * 1024;
    final builder = BytesBuilder(copy: false);
    var cursor = offset;
    final end = offset + boundedLength;
    while (cursor < end) {
      final requestLength = min(maxNativeRequest, end - cursor);
      final bytes = await Smb2NativeFsService.instance.readRange(
        serverId: serverId,
        smbPath: smbPath,
        offset: cursor,
        length: requestLength,
      );
      if (bytes == null || bytes.isEmpty) {
        throw StateError('Native libsmb2 Range read failed: $smbPath @ $cursor');
      }
      builder.add(bytes);
      cursor += bytes.length;
      if (bytes.length < requestLength) break;
    }
    return builder.takeBytes();
  }

  Future<void> prewarmContainerIndex({
    required String serverId,
    required String smbPath,
    required int totalSize,
    bool isWebDav = false,
  }) async {
    if (totalSize <= 0 || ThumbnailService.instance.isPausedForPlayback) return;
    final SmbServerConfig? webDavConfig =
        isWebDav ? WebDavService.instance.getConfig(serverId) : null;
    if (isWebDav ? webDavConfig == null : SmbService.instance.getConfig(serverId) == null) return;

    try {
      final lower = smbPath.toLowerCase();
      final head = await _readSlice(
        serverId,
        smbPath,
        0,
        min(128 * 1024, totalSize),
        totalSize,
        webDavConfig: webDavConfig,
      );
      if (head.length < 16) return;

      if (lower.endsWith('.mp4') ||
          lower.endsWith('.m4v') ||
          lower.endsWith('.mov')) {
        await _prewarmMp4(
          serverId,
          smbPath,
          head,
          totalSize,
          webDavConfig: webDavConfig,
        );
      } else if (lower.endsWith('.mkv') || lower.endsWith('.webm')) {
        await _prewarmMkv(
          serverId,
          smbPath,
          head,
          totalSize,
          webDavConfig: webDavConfig,
        );
      }
    } catch (e) {
      AppLogger.instance.log('SMB_STREAM_PROXY', '捕获异常(L243): $e');
    }
  }

  Future<void> _prewarmMp4(
    String serverId,
    String smbPath,
    Uint8List head,
    int totalSize, {
    SmbServerConfig? webDavConfig,
  }) async {
    int offset = 0;
    int steps = 0;
    while (offset + 8 <= totalSize && steps < 12) {
      steps++;
      final header = offset + 16 <= head.length
          ? Uint8List.sublistView(head, offset, offset + 16)
          : await _readSlice(serverId, smbPath, offset, 16, totalSize, webDavConfig: webDavConfig);
      if (header.length < 8) break;

      final bd = ByteData.sublistView(header);
      int boxSize = bd.getUint32(0);
      final type = String.fromCharCodes(header.sublist(4, 8));
      if (boxSize == 1) {
        if (header.length < 16) break;
        boxSize = bd.getUint64(8);
      } else if (boxSize == 0) {
        boxSize = totalSize - offset;
      }
      if (boxSize < 8) break;

      if (type == 'moov') {
        final warmLen = min(boxSize, 512 * 1024);
        await _readSlice(serverId, smbPath, offset, warmLen, totalSize, webDavConfig: webDavConfig);
        break;
      }
      offset += boxSize;
    }
  }

  Future<void> _prewarmMkv(
    String serverId,
    String smbPath,
    Uint8List head,
    int totalSize, {
    SmbServerConfig? webDavConfig,
  }) async {
    if (head.length < 32 ||
        head[0] != 0x1A ||
        head[1] != 0x45 ||
        head[2] != 0xDF ||
        head[3] != 0xA3) {
      return;
    }
    int pos = 4;
    final ebmlSize = _readEbmlSize(head, pos);
    if (ebmlSize == null) return;
    pos = ebmlSize.$2 + ebmlSize.$1;
    if (pos + 12 > head.length) return;
    if (head[pos] != 0x18 ||
        head[pos + 1] != 0x53 ||
        head[pos + 2] != 0x80 ||
        head[pos + 3] != 0x67) {
      return;
    }
    pos += 4;
    final segSize = _readEbmlSize(head, pos);
    if (segSize == null) return;
    final segmentDataStart = segSize.$2;

    int cur = segmentDataStart;
    final limit = min(head.length, segmentDataStart + 65536);
    while (cur + 6 < limit) {
      final id = _readEbmlId(head, cur);
      if (id == null) break;
      final size = _readEbmlSize(head, id.$2);
      if (size == null) break;
      final dataStart = size.$2;
      final dataEnd = dataStart + size.$1;

      if (id.$1 == 0x114D9B74) {
        final cuesOffset = _parseSeekHeadForCues(
          head,
          dataStart,
          min(dataEnd, head.length),
        );
        if (cuesOffset != null) {
          final absCues = segmentDataStart + cuesOffset;
          if (absCues >= 0 && absCues < totalSize) {
            await _readSlice(
              serverId,
              smbPath,
              absCues,
              256 * 1024,
              totalSize,
              webDavConfig: webDavConfig,
            );
          }
        }
        break;
      }
      if (id.$1 == 0x1F43B675) break;
      if (dataEnd <= cur) break;
      cur = dataEnd;
    }
  }

  int? _parseSeekHeadForCues(Uint8List buf, int start, int end) {
    int cur = start;
    while (cur + 4 < end) {
      final id = _readEbmlId(buf, cur);
      if (id == null) break;
      final sz = _readEbmlSize(buf, id.$2);
      if (sz == null) break;
      final childStart = sz.$2;
      final childEnd = min(end, childStart + sz.$1);
      if (id.$1 == 0x4DBB) {
        int? seekId;
        int? seekPos;
        int p = childStart;
        while (p + 3 < childEnd) {
          final cid = _readEbmlId(buf, p);
          if (cid == null) break;
          final csz = _readEbmlSize(buf, cid.$2);
          if (csz == null) break;
          final valStart = csz.$2;
          final valEnd = min(childEnd, valStart + csz.$1);
          if (cid.$1 == 0x53AB) {
            seekId = _readUint(buf, valStart, valEnd - valStart);
          } else if (cid.$1 == 0x53AC) {
            seekPos = _readUint(buf, valStart, valEnd - valStart);
          }
          if (valEnd <= p) break;
          p = valEnd;
        }
        if (seekId == 0x1C53BB6B && seekPos != null) return seekPos;
      }
      if (childEnd <= cur) break;
      cur = childEnd;
    }
    return null;
  }

  int _readUint(Uint8List buf, int offset, int len) {
    int val = 0;
    for (int i = 0; i < len; i++) {
      val = (val << 8) | buf[offset + i];
    }
    return val;
  }

  (int, int)? _readEbmlId(Uint8List buf, int offset) {
    if (offset >= buf.length) return null;
    final first = buf[offset];
    if (first == 0) return null;
    int len = 1;
    int mask = 0x80;
    while ((first & mask) == 0 && len <= 4) {
      mask >>= 1;
      len++;
    }
    if (len > 4 || offset + len > buf.length) return null;
    int val = 0;
    for (int i = 0; i < len; i++) {
      val = (val << 8) | buf[offset + i];
    }
    return (val, offset + len);
  }

  (int, int)? _readEbmlSize(Uint8List buf, int offset) {
    if (offset >= buf.length) return null;
    final first = buf[offset];
    if (first == 0) return null;
    int len = 1;
    int mask = 0x80;
    while ((first & mask) == 0 && len <= 8) {
      mask >>= 1;
      len++;
    }
    if (len > 8 || offset + len > buf.length) return null;
    int val = first & (mask - 1);
    for (int i = 1; i < len; i++) {
      val = (val << 8) | buf[offset + i];
    }
    return (val, offset + len);
  }


  Future<Map<String, dynamic>> _handleExternalFetch(
      Map<String, dynamic> args) async {
    final type = args['type'] as String? ?? '';
    if (type == '/stream_slice') {
      final serverId = args['serverId'] as String? ?? '';
      final smbPath = args['path'] as String? ?? '';
      final proto = args['proto'] as String? ?? 'smb';
      final totalSize = (args['size'] as num?)?.toInt() ?? 0;
      final offset = (args['offset'] as num?)?.toInt() ?? 0;
      final length = (args['length'] as num?)?.toInt() ?? 0;
      final isWebDav = proto == 'webdav';
      final webDavConfig =
          isWebDav ? WebDavService.instance.getConfig(serverId) : null;
      final smbConfig = isWebDav ? null : SmbService.instance.getConfig(serverId);
      if ((isWebDav ? webDavConfig == null : smbConfig == null) || totalSize <= 0) {
        return {'status': 502, 'bytes': Uint8List(0)};
      }
      final bytes = await _readSlice(
        serverId,
        smbPath,
        offset,
        length,
        totalSize,
        webDavConfig: webDavConfig,
      );
      return {'status': 200, 'bytes': bytes};
    }

    final query = Map<String, dynamic>.from(args['query'] as Map? ?? const {});
    if (type == '/comic_view') {
      final token = query['token'] as String?;
      final start = int.tryParse('${query['start'] ?? 0}') ?? 0;
      final div = int.tryParse('${query['div'] ?? 0}') ?? 0;
      final source = token != null ? _comicSources[token] : null;
      if (source == null) {
        return {'status': 404, 'contentType': 'text/plain', 'bytes': Uint8List(0)};
      }
      if (_nativeProxyPort > 0 && source is StreamingZipReader) {
        final zip = source;
        if (zip.canUseNativePageTransport) {
          await Smb2NativeFsService.instance.registerZipSource(
            token: token!,
            serverId: zip.item.requireServerId(),
            smbPath: zip.item.path,
            entries: zip.nativePageDescriptors,
          );
        }
      }
      final html = _renderComicViewHtml(token!, source, start, div);
      return {
        'status': 200,
        'contentType': 'text/html; charset=utf-8',
        'bytes': Uint8List.fromList(utf8.encode(html)),
      };
    }

    if (type == '/comic_page') {
      final token = query['token'] as String?;
      final idx = int.tryParse('${query['idx'] ?? ''}');
      final source = token != null ? _comicSources[token] : null;
      if (source == null || idx == null || idx < 0 || idx >= source.pageCount) {
        return {
          'status': 404,
          'contentType': 'text/plain',
          'bytes': Uint8List.fromList(utf8.encode('漫画会话已失效或页码不存在')),
        };
      }
      final res = await source.getPageResult(idx, prefetchNeighbors: false);
      final bytes = res.bytes;
      if (bytes == null || bytes.isEmpty) {
        return {
          'status': 502,
          'contentType': 'text/plain',
          'bytes': Uint8List.fromList(utf8.encode(res.error ?? '图片加载失败')),
        };
      }
      return {
        'status': 200,
        'contentType': _guessImageMimeType(bytes),
        'bytes': bytes,
      };
    }
    return {'status': 404, 'contentType': 'text/plain', 'bytes': Uint8List(0)};
  }


}
