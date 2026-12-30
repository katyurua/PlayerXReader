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
    } catch (_) {}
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

  Future<void> _handleRequest(HttpRequest req) async {
    try {
      if (req.uri.path == '/comic_view') {
        await _handleComicView(req);
        return;
      }
      if (req.uri.path == '/comic_page') {
        await _handleComicPage(req);
        return;
      }
      if (req.uri.path != '/stream') {
        req.response.statusCode = HttpStatus.notFound;
        await req.response.close();
        return;
      }

      final serverId = req.uri.queryParameters['serverId'];
      final smbPath = req.uri.queryParameters['path'];
      final sizeParam = int.tryParse(req.uri.queryParameters['size'] ?? '');
      final isPreview = req.uri.queryParameters['preview'] == '1';
      final isThumb = req.uri.queryParameters['thumb'] == '1' || isPreview;
      final isWebDav = req.uri.queryParameters['proto'] == 'webdav';

      if (serverId == null || smbPath == null) {
        req.response.statusCode = HttpStatus.badRequest;
        await req.response.close();
        return;
      }

      final SmbServerConfig? webDavConfig =
          isWebDav ? WebDavService.instance.getConfig(serverId) : null;
      final smbConfig = isWebDav ? null : SmbService.instance.getConfig(serverId);
      if ((isWebDav && webDavConfig == null) || (!isWebDav && smbConfig == null)) {
        req.response.statusCode = HttpStatus.serviceUnavailable;
        await req.response.close();
        return;
      }

      int totalSize = sizeParam ?? 0;
      if (totalSize <= 0 && !isWebDav) {
        totalSize = await Smb2NativeFsService.instance.openRangeFile(
              serverId: serverId,
              smbPath: smbPath,
            ) ?? 0;
      }
      final mime = _guessMimeType(smbPath);
      final rangeHeader = req.headers.value(HttpHeaders.rangeHeader);

      int start = 0;
      int end = totalSize > 0 ? totalSize - 1 : 0;
      bool isRange = false;

      if (rangeHeader != null && rangeHeader.startsWith('bytes=')) {
        isRange = true;
        final spec = rangeHeader.substring(6).split(',').first.trim();
        final parts = spec.split('-');
        if (parts[0].isNotEmpty) {
          start = int.tryParse(parts[0]) ?? 0;
        }
        if (parts.length > 1 && parts[1].isNotEmpty) {
          end = int.tryParse(parts[1]) ?? (totalSize - 1);
        } else if (parts[0].isEmpty && parts.length > 1) {
          final suffix = int.tryParse(parts[1]) ?? 0;
          start = max(0, totalSize - suffix);
          end = totalSize - 1;
        }
        if (totalSize > 0 && end >= totalSize) {
          end = totalSize - 1;
        }
      }

      if (totalSize <= 0) {
        req.response.statusCode = HttpStatus.ok;
        req.response.headers.contentType = ContentType.parse(mime);
        await req.response.close();
        return;
      }

      if (start > end || start >= totalSize) {
        req.response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
        req.response.headers
            .set(HttpHeaders.contentRangeHeader, 'bytes */$totalSize');
        await req.response.close();
        return;
      }

      if (isThumb && (end - start + 1) > 2 * 1024 * 1024) {
        // Cap open-ended thumbnail Range requests to 2 MB so mpv never drains 400 MB.
        end = start + 2 * 1024 * 1024 - 1;
        isRange = true;
      }
      final contentLength = end - start + 1;
      req.response.statusCode =
          isRange ? HttpStatus.partialContent : HttpStatus.ok;
      req.response.headers.contentType = ContentType.parse(mime);
      req.response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
      req.response.headers.contentLength = contentLength;
      if (isRange) {
        req.response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes $start-$end/$totalSize',
        );
      }

      if (req.method == 'HEAD') {
        await req.response.close();
        return;
      }

      bool clientClosed = false;
      req.response.done.then(
        (_) => clientClosed = true,
        onError: (_) => clientClosed = true,
      );

      int offset = start;
      if (isThumb) {
        AppLogger.instance.log('PROXY', 'Thumb Range $start-$end/$totalSize (${end - start + 1} B) $smbPath');
        // Exact-range read with strict backpressure & instant abort on close.
        while (offset <= end && !clientClosed) {
          if (!isPreview && (ThumbnailService.instance.isPausedForPlayback || ThumbnailService.instance.isThumbPathCanceled(serverId, smbPath))) break;
          final toRead = min(128 * 1024, end - offset + 1);
          final chunk = await _readSlice(
            serverId,
            smbPath,
            offset,
            toRead,
            totalSize,
            webDavConfig: webDavConfig,
          );
          if (chunk.isEmpty || clientClosed) break;
          req.response.add(chunk);
          await req.response.flush();
          offset += chunk.length;
        }
      } else {
        final playGen = _playbackGeneration;
        AppLogger.instance.log('PROXY', 'Play Range $start-$end/$totalSize (gen=$playGen) $smbPath');
        while (offset <= end && !clientClosed && playGen == _playbackGeneration) {
          final take = min(512 * 1024, end - offset + 1);
          final block = await _readSlice(
            serverId,
            smbPath,
            offset,
            take,
            totalSize,
            webDavConfig: webDavConfig,
          );
          if (block.length != take || clientClosed || playGen != _playbackGeneration) break;
          try {
            req.response.add(block);
            await req.response.flush();
          } catch (_) {
            clientClosed = true;
            break;
          }
          offset += block.length;
        }
        AppLogger.instance.log(
          'PROXY',
          'Play Range 结束: sent=${offset - start} B, closed=$clientClosed, aborted=${playGen != _playbackGeneration}',
        );
      }
      if (!clientClosed) {
        await req.response.close();
      }
    } catch (_) {
      try {
        await req.response.close();
      } catch (_) {}
    }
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

  Future<void> _handleComicView(HttpRequest req) async {
    final token = req.uri.queryParameters['token'];
    final start = int.tryParse(req.uri.queryParameters['start'] ?? '0') ?? 0;
    final div = int.tryParse(req.uri.queryParameters['div'] ?? '0') ?? 0;
    final source = token != null ? _comicSources[token] : null;
    if (source == null) {
      req.response.statusCode = HttpStatus.notFound;
      await req.response.close();
      return;
    }

    final htmlBytes = utf8.encode(_renderComicViewHtml(token!, source, start, div));
    req.response.statusCode = HttpStatus.ok;
    req.response.headers.contentType = ContentType.html;
    req.response.headers.contentLength = htmlBytes.length;
    req.response.add(htmlBytes);
    await req.response.close();
  }

  String _renderComicViewHtml(
      String token, ComicPageSource source, int start, int div) {
    final count = source.pageCount;
    final clampedStart = count > 0 ? start.clamp(0, count - 1) : 0;
    final encToken = Uri.encodeComponent(token!);
    final buf = StringBuffer();
    buf.writeln('<!DOCTYPE html>');
    buf.writeln('<html><head><meta charset="utf-8">');
    buf.writeln('<meta name="viewport" content="width=device-width, initial-scale=1.0, maximum-scale=5.0, user-scalable=yes">');
    buf.writeln('<style>');
    buf.writeln('html, body { margin: 0; padding: 0; background: #000; color: #fff; font-family: sans-serif; -webkit-tap-highlight-color: transparent; }');
    buf.writeln('.strip { display: flex; flex-direction: column; width: 100%; }');
    buf.writeln('.page-box { position: relative; width: 100%; min-height: 360px; background: #111; margin-bottom: ${div}px; display: flex; align-items: center; justify-content: center; overflow: hidden; }');
    buf.writeln('.page-box:last-child { margin-bottom: 0; }');
    buf.writeln('.page-box.loaded { min-height: 0; background: #000; }');
    buf.writeln('.page-img { display: block; width: 100%; height: auto; }');
    buf.writeln('.page-status { position: absolute; inset: 0; display: flex; flex-direction: column; align-items: center; justify-content: center; padding: 16px; text-align: center; box-sizing: border-box; color: #999; font-size: 13px; }');
    buf.writeln('.page-box.loaded .page-status { display: none; }');
    buf.writeln('.err-text { color: #ff6b6b; font-size: 13px; line-height: 1.5; margin-bottom: 10px; word-break: break-word; }');
    buf.writeln('.retry-btn { background: #2b3547; color: #fff; border: 1px solid #4f8ef7; border-radius: 6px; padding: 6px 14px; font-size: 13px; }');
    buf.writeln('</style></head><body><div class="strip">');
    for (int i = 0; i < count; i++) {
      final ratio = source.pageRatios[i];
      final styleAttr = ratio != null && ratio > 0
          ? ' style="aspect-ratio: ${ratio.toStringAsFixed(4)};"'
          : '';
      buf.writeln('<div class="page-box" data-idx="$i" data-src="/comic_page?token=$encToken&idx=$i"$styleAttr><img class="page-img" decoding="async"><div class="page-status">第 ${i + 1} 页加载中...</div></div>');
    }
    buf.writeln('</div><script>');
    buf.writeln('(function(){');
    buf.writeln('  var boxes = Array.prototype.slice.call(document.querySelectorAll(".page-box"));');
    buf.writeln('  var states = new Array(boxes.length).fill(0);'); // 0=idle,1=loading,2=done,3=error
    buf.writeln('  var currentPage = $clampedStart;');
    buf.writeln('  var userScrolled = false;');
    buf.writeln('  var rafPending = false;');
    buf.writeln('  var activeCount = 0;');
    buf.writeln('  var MAX_CONCURRENT = 6;');
    buf.writeln('  var controllers = {};');
    buf.writeln('  var lastScrollY = window.scrollY || 0;');
    buf.writeln('  var scrollDir = 1;'); // 1=down (forward), -1=up (backward)
    buf.writeln('  window.scrollToPage = function(idx) {');
    buf.writeln('    var el = boxes[idx];');
    buf.writeln('    if (el) { currentPage = idx; el.scrollIntoView({ behavior: "auto", block: "start" }); scheduleLoads(); }');
    buf.writeln('  };');
    buf.writeln('  function showError(idx, msg) {');
    buf.writeln('    states[idx] = 3;');
    buf.writeln('    var box = boxes[idx];');
    buf.writeln('    box.classList.remove("loaded");');
    buf.writeln('    var st = box.querySelector(".page-status");');
    buf.writeln('    st.innerHTML = "";');
    buf.writeln('    var err = document.createElement("div");');
    buf.writeln('    err.className = "err-text";');
    buf.writeln('    err.textContent = "第 " + (idx + 1) + " 页" + (msg || "加载失败");');
    buf.writeln('    var btn = document.createElement("button");');
    buf.writeln('    btn.className = "retry-btn";');
    buf.writeln('    btn.textContent = "点击重试";');
    buf.writeln('    btn.addEventListener("click", function(ev) {');
    buf.writeln('      ev.stopPropagation();');
    buf.writeln('      states[idx] = 0;');
    buf.writeln('      st.textContent = "第 " + (idx + 1) + " 页重试中...";');
    buf.writeln('      scheduleLoads();');
    buf.writeln('    });');
    buf.writeln('    st.appendChild(err);');
    buf.writeln('    st.appendChild(btn);');
    buf.writeln('  }');
    buf.writeln('  function abortFarRequests() {');
    buf.writeln('    var vh = window.innerHeight || 800;');
    buf.writeln('    var topLimit = scrollDir >= 0 ? -vh * 3.5 : -vh * 7.5;');
    buf.writeln('    var botLimit = scrollDir >= 0 ? vh * 8.0 : vh * 4.0;');
    buf.writeln('    var keys = Object.keys(controllers);');
    buf.writeln('    for (var k = 0; k < keys.length; k++) {');
    buf.writeln('      var idx = parseInt(keys[k], 10);');
    buf.writeln('      if (states[idx] !== 1) continue;');
    buf.writeln('      var r = boxes[idx].getBoundingClientRect();');
    buf.writeln('      if (r.bottom < topLimit || r.top > botLimit) {');
    buf.writeln('        try { controllers[idx].abort(); } catch (_) {}');
    buf.writeln('        delete controllers[idx];');
    buf.writeln('        states[idx] = 0;');
    buf.writeln('      }');
    buf.writeln('    }');
    buf.writeln('  }');
    buf.writeln('  function startFetch(idx) {');
    buf.writeln('    states[idx] = 1;');
    buf.writeln('    activeCount++;');
    buf.writeln('    var ctrl = (typeof AbortController !== "undefined") ? new AbortController() : null;');
    buf.writeln('    if (ctrl) controllers[idx] = ctrl;');
    buf.writeln('    var box = boxes[idx];');
    buf.writeln('    var img = box.querySelector(".page-img");');
    buf.writeln('    var url = box.getAttribute("data-src");');
    buf.writeln('    var opts = ctrl ? { signal: ctrl.signal } : undefined;');
    buf.writeln('    fetch(url, opts).then(function(res) {');
    buf.writeln('      if (!res.ok) {');
    buf.writeln('        return res.text().then(function(txt) { throw new Error(txt || ("HTTP " + res.status)); });');
    buf.writeln('      }');
    buf.writeln('      return res.blob();');
    buf.writeln('    }).then(function(blob) {');
    buf.writeln('      if ((ctrl && ctrl.signal.aborted) || (ctrl && controllers[idx] !== ctrl)) return;');
    buf.writeln('      var objUrl = URL.createObjectURL(blob);');
    buf.writeln('      img.onload = function() {');
    buf.writeln('        var markReady = function() {');
    buf.writeln('          URL.revokeObjectURL(objUrl);');
    buf.writeln('          if (ctrl && controllers[idx] && controllers[idx] !== ctrl) return;');
    buf.writeln('          states[idx] = 2;');
    buf.writeln('          box.classList.add("loaded");');
    buf.writeln('          box.style.aspectRatio = "";');
    buf.writeln('          if ($clampedStart > 0 && idx <= $clampedStart && !userScrolled) window.scrollToPage($clampedStart);');
    buf.writeln('        };');
    buf.writeln('        if (img.decode) { img.decode().then(markReady, markReady); } else { markReady(); }');
    buf.writeln('      };');
    buf.writeln('      img.onerror = function() {');
    buf.writeln('        URL.revokeObjectURL(objUrl);');
    buf.writeln('        if (ctrl && controllers[idx] !== ctrl) return;');
    buf.writeln('        showError(idx, "图片解码失败（格式不支持或文件损坏）");');
    buf.writeln('      };');
    buf.writeln('      img.src = objUrl;');
    buf.writeln('    }).catch(function(e) {');
    buf.writeln('      if (ctrl && controllers[idx] !== ctrl) return;');
    buf.writeln('      if ((e && e.name === "AbortError") || (ctrl && ctrl.signal.aborted)) {');
    buf.writeln('        if (states[idx] === 1) states[idx] = 0;');
    buf.writeln('        return;');
    buf.writeln('      }');
    buf.writeln('      showError(idx, e && e.message ? e.message : "加载失败");');
    buf.writeln('    }).finally(function() {');
    buf.writeln('      if (controllers[idx] === ctrl) delete controllers[idx];');
    buf.writeln('      activeCount--;');
    buf.writeln('      if (activeCount < 0) activeCount = 0;');
    buf.writeln('      scheduleLoads();');
    buf.writeln('    });');
    buf.writeln('  }');
    buf.writeln('  function scheduleLoads() {');
    buf.writeln('    var sy = window.scrollY || 0;');
    buf.writeln('    if (Math.abs(sy - lastScrollY) > 4) {');
    buf.writeln('      scrollDir = sy >= lastScrollY ? 1 : -1;');
    buf.writeln('      lastScrollY = sy;');
    buf.writeln('    }');
    buf.writeln('    abortFarRequests();');
    buf.writeln('    var vh = window.innerHeight || 800;');
    buf.writeln('    var mid = vh / 2;');
    buf.writeln('    var behindMargin = vh * 2.0;');
    buf.writeln('    var aheadMargin = vh * 6.0;');
    buf.writeln('    var minTop = scrollDir >= 0 ? -behindMargin : -aheadMargin;');
    buf.writeln('    var maxBot = scrollDir >= 0 ? vh + aheadMargin : vh + behindMargin;');
    buf.writeln('    while (activeCount < MAX_CONCURRENT) {');
    buf.writeln('      var bestIdx = -1;');
    buf.writeln('      var bestScore = Infinity;');
    buf.writeln('      for (var i = 0; i < boxes.length; i++) {');
    buf.writeln('        if (states[i] !== 0) continue;');
    buf.writeln('        var r = boxes[i].getBoundingClientRect();');
    buf.writeln('        if (r.bottom < minTop || r.top > maxBot) continue;');
    buf.writeln('        var c = (r.top + r.bottom) / 2;');
    buf.writeln('        var isVisible = (r.bottom >= 0 && r.top <= vh);');
    buf.writeln('        var isAhead = scrollDir >= 0 ? (r.top >= 0) : (r.bottom <= vh);');
    buf.writeln('        var score;');
    buf.writeln('        if (isVisible) {');
    buf.writeln('          score = Math.abs(c - mid);');
    buf.writeln('        } else if (isAhead) {');
    buf.writeln('          score = 10000 + Math.abs(c - mid);');
    buf.writeln('        } else {');
    buf.writeln('          score = 100000 + Math.abs(c - mid);');
    buf.writeln('        }');
    buf.writeln('        if (score < bestScore) { bestScore = score; bestIdx = i; }');
    buf.writeln('      }');
    buf.writeln('      if (bestIdx < 0) break;');
    buf.writeln('      startFetch(bestIdx);');
    buf.writeln('    }');
    buf.writeln('  }');
    buf.writeln('  if ($clampedStart > 0) {');
    buf.writeln('    window.scrollToPage($clampedStart);');
    buf.writeln('    window.addEventListener("touchstart", function(){ userScrolled = true; }, { passive: true, once: true });');
    buf.writeln('  }');
    buf.writeln('  scheduleLoads();');
    buf.writeln('  function updateCurrentPage() {');
    buf.writeln('    rafPending = false;');
    buf.writeln('    scheduleLoads();');
    buf.writeln('    var total = boxes.length;');
    buf.writeln('    if (total === 0) return;');
    buf.writeln('    var vh = window.innerHeight || 800;');
    buf.writeln('    var mid = vh / 2;');
    buf.writeln('    var bestIdx = currentPage;');
    buf.writeln('    var bestDist = Infinity;');
    buf.writeln('    var winStart = Math.max(0, currentPage - 12);');
    buf.writeln('    var winEnd = Math.min(total - 1, currentPage + 12);');
    buf.writeln('    for (var i = winStart; i <= winEnd; i++) {');
    buf.writeln('      var r = boxes[i].getBoundingClientRect();');
    buf.writeln('      if (r.bottom < -vh || r.top > vh * 2) continue;');
    buf.writeln('      var c = (r.top + r.bottom) / 2;');
    buf.writeln('      var d = Math.abs(c - mid);');
    buf.writeln('      if (d < bestDist) { bestDist = d; bestIdx = i; }');
    buf.writeln('    }');
    buf.writeln('    if (bestDist === Infinity && total > 25) {');
    buf.writeln('      var lo = 0, hi = total - 1, pivot = 0;');
    buf.writeln('      while (lo <= hi) {');
    buf.writeln('        var m = (lo + hi) >> 1;');
    buf.writeln('        var mr = boxes[m].getBoundingClientRect();');
    buf.writeln('        if (mr.bottom < mid) { lo = m + 1; pivot = Math.min(total - 1, m + 1); }');
    buf.writeln('        else if (mr.top > mid) { hi = m - 1; pivot = Math.max(0, m - 1); }');
    buf.writeln('        else { pivot = m; break; }');
    buf.writeln('      }');
    buf.writeln('      var bStart = Math.max(0, pivot - 4);');
    buf.writeln('      var bEnd = Math.min(total - 1, pivot + 4);');
    buf.writeln('      for (var j = bStart; j <= bEnd; j++) {');
    buf.writeln('        var br = boxes[j].getBoundingClientRect();');
    buf.writeln('        var bc = (br.top + br.bottom) / 2;');
    buf.writeln('        var bd = Math.abs(bc - mid);');
    buf.writeln('        if (bd < bestDist) { bestDist = bd; bestIdx = j; }');
    buf.writeln('      }');
    buf.writeln('    }');
    buf.writeln('    if (bestIdx !== currentPage) {');
    buf.writeln('      currentPage = bestIdx;');
    buf.writeln('      if (window.PxrComic) PxrComic.postMessage(JSON.stringify({ type: "page", page: bestIdx }));');
    buf.writeln('    }');
    buf.writeln('  }');
    buf.writeln('  window.addEventListener("scroll", function() {');
    buf.writeln('    if (!rafPending) { rafPending = true; requestAnimationFrame(updateCurrentPage); }');
    buf.writeln('  }, { passive: true });');
    buf.writeln('  document.addEventListener("click", function(e) {');
    buf.writeln('    if (e.target && e.target.classList && e.target.classList.contains("retry-btn")) return;');
    buf.writeln('    var ny = window.innerHeight > 0 ? (e.clientY / window.innerHeight) : 0.5;');
    buf.writeln('    if (window.PxrComic) PxrComic.postMessage(JSON.stringify({ type: "tap", ny: ny }));');
    buf.writeln('  });');
    buf.writeln('})();');
    buf.writeln('</script></body></html>');

    return buf.toString();
  }

  Future<void> _handleComicPage(HttpRequest req) async {
    final token = req.uri.queryParameters['token'];
    final idx = int.tryParse(req.uri.queryParameters['idx'] ?? '');
    final source = token != null ? _comicSources[token] : null;
    if (source == null || idx == null || idx < 0 || idx >= source.pageCount) {
      req.response.statusCode = HttpStatus.notFound;
      req.response.headers.contentType = ContentType.text;
      req.response.write('漫画会话已失效或页码不存在');
      await req.response.close();
      return;
    }

    final res = await source.getPageResult(idx, prefetchNeighbors: false);
    final bytes = res.bytes;
    if (bytes == null || bytes.isEmpty) {
      final errBytes = utf8.encode(res.error ?? '图片加载失败');
      req.response.statusCode = HttpStatus.badGateway;
      req.response.headers.contentType = ContentType.text;
      req.response.headers.contentLength = errBytes.length;
      req.response.add(errBytes);
      await req.response.close();
      return;
    }

    final mime = _guessImageMimeType(bytes);
    req.response.statusCode = HttpStatus.ok;
    req.response.headers.contentType = ContentType.parse(mime);
    req.response.headers.set(HttpHeaders.cacheControlHeader, 'public, max-age=3600');
    req.response.headers.contentLength = bytes.length;
    req.response.add(bytes);
    await req.response.close();
  }

  String _guessImageMimeType(Uint8List bytes) {
    if (bytes.length >= 4) {
      if (bytes[0] == 0xFF && bytes[1] == 0xD8 && bytes[2] == 0xFF) {
        return 'image/jpeg';
      }
      if (bytes[0] == 0x89 && bytes[1] == 0x50 && bytes[2] == 0x4E && bytes[3] == 0x47) {
        return 'image/png';
      }
      if (bytes[0] == 0x47 && bytes[1] == 0x49 && bytes[2] == 0x46 && bytes[3] == 0x38) {
        return 'image/gif';
      }
      if (bytes.length >= 12 &&
          bytes[0] == 0x52 && bytes[1] == 0x49 && bytes[2] == 0x46 && bytes[3] == 0x46 &&
          bytes[8] == 0x57 && bytes[9] == 0x45 && bytes[10] == 0x42 && bytes[11] == 0x50) {
        return 'image/webp';
      }
    }
    return 'image/jpeg';
  }

  String _guessMimeType(String filePath) {
    final lower = filePath.toLowerCase();
    if (lower.endsWith('.mp4') || lower.endsWith('.m4v')) return 'video/mp4';
    if (lower.endsWith('.mkv')) return 'video/x-matroska';
    if (lower.endsWith('.webm')) return 'video/webm';
    if (lower.endsWith('.avi')) return 'video/x-msvideo';
    if (lower.endsWith('.mov')) return 'video/quicktime';
    if (lower.endsWith('.ts') || lower.endsWith('.m2ts')) return 'video/mp2t';
    if (lower.endsWith('.mp3')) return 'audio/mpeg';
    if (lower.endsWith('.flac')) return 'audio/flac';
    return 'application/octet-stream';
  }
}
