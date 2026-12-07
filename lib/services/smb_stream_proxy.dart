import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';
import 'package:flutter/services.dart';
import 'package:dart_smb2/dart_smb2.dart';
import '../models/smb_server.dart';
import '../models/playback_settings.dart';
import '../models/smb_settings.dart';
import 'app_logger.dart';
import 'isolate_http_proxy.dart';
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
  static const MethodChannel _nativeSmbChannel = MethodChannel(
    'com.katyurua.playerxreader/native_smb',
  );
  final IsolateHttpProxy _isolateProxy = IsolateHttpProxy();
  int _nativeProxyPort = 0;

  int _blockSize = 128 * 1024;
  int _readAheadBlocks = 2;
  int _maxCacheBytes = 64 * 1024 * 1024;
  bool _expNativeSmbEnabled = false;
  bool _expProxyOptEnabled = false;
  ExpProxyMode _expProxyMode = ExpProxyMode.isolateProxy;

  int get activePort {
    if (_expProxyOptEnabled) {
      if (_expProxyMode == ExpProxyMode.isolateProxy && _isolateProxy.port > 0) {
        return _isolateProxy.port;
      }
      if (_expProxyMode == ExpProxyMode.nativeProxy && _nativeProxyPort > 0) {
        return _nativeProxyPort;
      }
    }
    return port;
  }
  final _blockCache = LinkedHashMap<String, Uint8List>();
  int _cachedBytes = 0;
  final _inFlightBlocks = <String, Future<Uint8List>>{};
  int _playbackGeneration = 0;

  void cancelPlaybackStreams() {
    _playbackGeneration++;
    AppLogger.instance.log('PROXY', '已终止活跃播放流与预读任务 (gen=$_playbackGeneration)');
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

  Future<void> syncNativeSmbConfig(SmbServerConfig srv) async {
    if (!Platform.isAndroid) return;
    try {
      await _nativeSmbChannel.invokeMethod('setEnabled', {'enabled': true});
      await _nativeSmbChannel.invokeMethod('syncSmbConfigs', {
        'configs': [
          {
            'id': srv.id,
            'host': srv.host,
            'port': srv.port,
            'share': srv.share,
            'username': srv.username,
            'password': srv.password,
            'domain': srv.domain,
            'seal': srv.requireEncryption,
            'timeoutSec': 30,
          }
        ],
      });
    } catch (_) {}
  }

  Future<void> reloadSettings() async {
    final s = await SmbSettings.load();
    final ps = await PlaybackSettings.load();
    final newSize = s.blockSizeKb * 1024;
    if (newSize != _blockSize) {
      _blockSize = newSize;
      _blockCache.clear();
      _cachedBytes = 0;
    }
    _readAheadBlocks = s.readAheadBlocks;
    _maxCacheBytes = ps.proxyCacheMb * 1024 * 1024;
    _expProxyOptEnabled = s.expProxyOptEnabled;
    _expProxyMode = s.expProxyMode;
    while (_cachedBytes > _maxCacheBytes && _blockCache.isNotEmpty) {
      final removed = _blockCache.remove(_blockCache.keys.first);
      if (removed != null) _cachedBytes -= removed.length;
    }
    await _syncIsolationProxy();
  }

  Future<void> _syncIsolationProxy() async {
    if (!_expProxyOptEnabled) {
      _isolateProxy.stop();
      if (_nativeProxyPort > 0 && Platform.isAndroid) {
        _nativeProxyPort = 0;
        try {
          await _nativeProxyChannel.invokeMethod('stopProxy');
        } catch (_) {}
      }
      return;
    }

    if (_expProxyMode == ExpProxyMode.isolateProxy) {
      if (_nativeProxyPort > 0 && Platform.isAndroid) {
        _nativeProxyPort = 0;
        try {
          await _nativeProxyChannel.invokeMethod('stopProxy');
        } catch (_) {}
      }
      await _isolateProxy.ensureStarted(onFetch: _handleExternalFetch);
    } else if (_expProxyMode == ExpProxyMode.nativeProxy && Platform.isAndroid) {
      _isolateProxy.stop();
      try {
        final p = await _nativeProxyChannel.invokeMethod<int>('startProxy');
        _nativeProxyPort = p ?? 0;
      } catch (_) {
        _nativeProxyPort = 0;
      }
    }
  }

  int get estimatedCacheBytes => _cachedBytes;

  void clearVideoCache() {
    _blockCache.clear();
    _cachedBytes = 0;
  }

  final Map<String, ComicPageSource> _comicSources = {};

  void registerComicSource(String token, ComicPageSource source) {
    _comicSources[token] = source;
  }

  void unregisterComicSource(String token) {
    _comicSources.remove(token);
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
    if (isWebDav && _expProxyOptEnabled && _expProxyMode == ExpProxyMode.nativeProxy && Platform.isAndroid) {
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
    } else if (!isWebDav && _expNativeSmbEnabled && Platform.isAndroid) {
      final srv = SmbService.instance.getConfig(serverId);
      if (srv != null) {
        unawaited(_nativeSmbChannel.invokeMethod('syncSmbConfigs', {
          'configs': [
            {
              'id': srv.id,
              'host': srv.host,
              'port': srv.port,
              'share': srv.share,
              'username': srv.username,
              'password': srv.password,
              'domain': srv.domain,
              'seal': srv.requireEncryption,
              'timeoutSec': 30,
            }
          ],
        }).catchError((_) {}));
      }
    }
    return 'http://127.0.0.1:$activePort/stream?serverId=$encodedId&path=$encodedPath&size=$size$thumbParam$previewParam$protoParam';
  }

  Future<Uint8List> _readBlock(
    Smb2Pool? pool,
    String serverId,
    String smbPath,
    int blockIndex,
    int totalSize, {
    bool readAhead = true,
    int? playGen,
    SmbServerConfig? webDavConfig,
  }) async {
    if (playGen != null && playGen != _playbackGeneration) return Uint8List(0);
    final key = '${webDavConfig != null ? "dav" : "smb"}|$serverId|$smbPath|$_blockSize|$blockIndex';
    final cached = _blockCache.remove(key);
    if (cached != null) {
      _blockCache[key] = cached;
      if (readAhead && (playGen == null || playGen == _playbackGeneration)) {
        _triggerReadAhead(pool, serverId, smbPath, blockIndex, totalSize,
            playGen: playGen, webDavConfig: webDavConfig);
      }
      return cached;
    }

    final existing = _inFlightBlocks[key];
    if (existing != null) return existing;

    final future = () async {
      final offset = blockIndex * _blockSize;
      if (offset >= totalSize) return Uint8List(0);
      final toRead = min(_blockSize, totalSize - offset);
      Uint8List bytes;
      if (webDavConfig != null) {
        bytes = await WebDavService.instance.readRange(
          webDavConfig,
          smbPath,
          offset: offset,
          length: toRead,
        );
      } else {
        Uint8List? nativeBytes;
        if (_expNativeSmbEnabled && Platform.isAndroid) {
          try {
            nativeBytes = await _nativeSmbChannel.invokeMethod<Uint8List>(
              'readFileRange',
              {
                'serverId': serverId,
                'path': smbPath,
                'offset': offset,
                'length': toRead,
              },
            );
          } catch (_) {
            nativeBytes = null;
          }
        }
        bytes = nativeBytes ??
            await pool!.readFileRange(
              smbPath,
              offset: offset,
              length: toRead,
            );
      }
      final maxBlocks = max(16, _maxCacheBytes ~/ _blockSize);
      while ((_blockCache.length >= maxBlocks || _cachedBytes > _maxCacheBytes) &&
          _blockCache.isNotEmpty) {
        final removed = _blockCache.remove(_blockCache.keys.first);
        if (removed != null) _cachedBytes -= removed.length;
      }
      final prev = _blockCache.remove(key);
      if (prev != null) _cachedBytes -= prev.length;
      _blockCache[key] = bytes;
      _cachedBytes += bytes.length;
      return bytes;
    }();

    _inFlightBlocks[key] = future;
    try {
      final data = await future;
      if (readAhead && data.isNotEmpty && (playGen == null || playGen == _playbackGeneration)) {
        _triggerReadAhead(pool, serverId, smbPath, blockIndex, totalSize,
            playGen: playGen, webDavConfig: webDavConfig);
      }
      return data;
    } finally {
      _inFlightBlocks.remove(key);
    }
  }

  void _triggerReadAhead(
    Smb2Pool? pool,
    String serverId,
    String smbPath,
    int currentBlock,
    int totalSize, {
    int? playGen,
    SmbServerConfig? webDavConfig,
  }) {
    for (int i = 1; i <= _readAheadBlocks; i++) {
      if (playGen != null && playGen != _playbackGeneration) break;
      final nextBlock = currentBlock + i;
      if (nextBlock * _blockSize >= totalSize) break;
      final key = '${webDavConfig != null ? "dav" : "smb"}|$serverId|$smbPath|$_blockSize|$nextBlock';
      if (_blockCache.containsKey(key) || _inFlightBlocks.containsKey(key)) {
        continue;
      }
      unawaited(
        _readBlock(
          pool,
          serverId,
          smbPath,
          nextBlock,
          totalSize,
          readAhead: false,
          playGen: playGen,
          webDavConfig: webDavConfig,
        ).catchError((_) => Uint8List(0)),
      );
    }
  }

  Future<Uint8List> _readSlice(
    Smb2Pool? pool,
    String serverId,
    String smbPath,
    int offset,
    int length,
    int totalSize, {
    SmbServerConfig? webDavConfig,
  }) async {
    if (offset >= totalSize || length <= 0) return Uint8List(0);
    final end = min(totalSize, offset + length);
    final out = BytesBuilder(copy: false);
    int cur = offset;
    while (cur < end) {
      final bIdx = cur ~/ _blockSize;
      final bOff = cur % _blockSize;
      final block = await _readBlock(
        pool,
        serverId,
        smbPath,
        bIdx,
        totalSize,
        readAhead: false,
        webDavConfig: webDavConfig,
      );
      if (block.isEmpty || bOff >= block.length) break;
      final take = min(end - cur, block.length - bOff);
      out.add(Uint8List.sublistView(block, bOff, bOff + take));
      cur += take;
    }
    return out.takeBytes();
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
    final Smb2Pool? pool =
        isWebDav ? null : SmbService.instance.getCachedPool(serverId);
    if (pool == null && webDavConfig == null) return;

    try {
      final lower = smbPath.toLowerCase();
      final head = await _readBlock(
        pool,
        serverId,
        smbPath,
        0,
        totalSize,
        readAhead: false,
        webDavConfig: webDavConfig,
      );
      if (head.length < 16) return;

      if (lower.endsWith('.mp4') ||
          lower.endsWith('.m4v') ||
          lower.endsWith('.mov')) {
        await _prewarmMp4(
          pool,
          serverId,
          smbPath,
          head,
          totalSize,
          webDavConfig: webDavConfig,
        );
      } else if (lower.endsWith('.mkv') || lower.endsWith('.webm')) {
        await _prewarmMkv(
          pool,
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
    Smb2Pool? pool,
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
          : await _readSlice(pool, serverId, smbPath, offset, 16, totalSize, webDavConfig: webDavConfig);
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
        await _readSlice(pool, serverId, smbPath, offset, warmLen, totalSize, webDavConfig: webDavConfig);
        break;
      }
      offset += boxSize;
    }
  }

  Future<void> _prewarmMkv(
    Smb2Pool? pool,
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
              pool,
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
      final Smb2Pool? pool =
          isWebDav ? null : SmbService.instance.getCachedPool(serverId);
      if (pool == null && webDavConfig == null) {
        req.response.statusCode = HttpStatus.serviceUnavailable;
        await req.response.close();
        return;
      }

      final totalSize = sizeParam ?? (pool != null ? (await pool.stat(smbPath)).size : 0);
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
            pool,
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
          final bIdx = offset ~/ _blockSize;
          final bOff = offset % _blockSize;
          final block = await _readBlock(
            pool,
            serverId,
            smbPath,
            bIdx,
            totalSize,
            readAhead: true,
            playGen: playGen,
            webDavConfig: webDavConfig,
          );
          if (block.isEmpty || bOff >= block.length || clientClosed || playGen != _playbackGeneration) break;
          final take = min(end - offset + 1, block.length - bOff);
          try {
            req.response.add(Uint8List.sublistView(block, bOff, bOff + take));
            await req.response.flush();
          } catch (_) {
            clientClosed = true;
            break;
          }
          offset += take;
        }
        AppLogger.instance.log(
          'PROXY',
          'Play Range 结束: sent=${offset - start} B, closed=$clientClosed, aborted=${playGen != _playbackGeneration}',
        );
      }
      if (!clientClosed) {
        await req.response.close();
      }
    } on Smb2Exception {
      try {
        req.response.statusCode = HttpStatus.badGateway;
        await req.response.close();
      } catch (_) {}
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
      Smb2Pool? pool;
      if (!isWebDav) {
        pool = SmbService.instance.getCachedPool(serverId);
        if (pool == null) {
          final cfg = SmbService.instance.getConfig(serverId);
          if (cfg != null) {
            pool = await SmbService.instance.getPool(cfg);
          }
        }
      }
      if ((pool == null && webDavConfig == null) || totalSize <= 0) {
        return {'status': 502, 'bytes': Uint8List(0)};
      }
      final bytes = await _readSlice(
        pool,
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
    buf.writeln('  var MAX_CONCURRENT = 3;');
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
    buf.writeln('  function startFetch(idx) {');
    buf.writeln('    states[idx] = 1;');
    buf.writeln('    activeCount++;');
    buf.writeln('    var box = boxes[idx];');
    buf.writeln('    var img = box.querySelector(".page-img");');
    buf.writeln('    var url = box.getAttribute("data-src");');
    buf.writeln('    fetch(url).then(function(res) {');
    buf.writeln('      if (!res.ok) {');
    buf.writeln('        return res.text().then(function(txt) { throw new Error(txt || ("HTTP " + res.status)); });');
    buf.writeln('      }');
    buf.writeln('      return res.blob();');
    buf.writeln('    }).then(function(blob) {');
    buf.writeln('      var objUrl = URL.createObjectURL(blob);');
    buf.writeln('      img.onload = function() {');
    buf.writeln('        states[idx] = 2;');
    buf.writeln('        box.classList.add("loaded");');
    buf.writeln('        box.style.aspectRatio = "";');
    buf.writeln('        if ($clampedStart > 0 && idx <= $clampedStart && !userScrolled) window.scrollToPage($clampedStart);');
    buf.writeln('      };');
    buf.writeln('      img.onerror = function() {');
    buf.writeln('        URL.revokeObjectURL(objUrl);');
    buf.writeln('        showError(idx, "图片解码失败（格式不支持或文件损坏）");');
    buf.writeln('      };');
    buf.writeln('      img.src = objUrl;');
    buf.writeln('    }).catch(function(e) {');
    buf.writeln('      showError(idx, e && e.message ? e.message : "加载失败");');
    buf.writeln('    }).finally(function() {');
    buf.writeln('      activeCount--;');
    buf.writeln('      scheduleLoads();');
    buf.writeln('    });');
    buf.writeln('  }');
    buf.writeln('  function scheduleLoads() {');
    buf.writeln('    while (activeCount < MAX_CONCURRENT) {');
    buf.writeln('      var mid = window.innerHeight / 2;');
    buf.writeln('      var preloadMargin = window.innerHeight * 2.5;');
    buf.writeln('      var bestIdx = -1;');
    buf.writeln('      var bestScore = Infinity;');
    buf.writeln('      for (var i = 0; i < boxes.length; i++) {');
    buf.writeln('        if (states[i] !== 0) continue;');
    buf.writeln('        var r = boxes[i].getBoundingClientRect();');
    buf.writeln('        if (r.bottom < -preloadMargin || r.top > window.innerHeight + preloadMargin) continue;');
    buf.writeln('        var c = (r.top + r.bottom) / 2;');
    buf.writeln('        var score = Math.abs(c - mid);');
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
    buf.writeln('    var mid = window.innerHeight / 2;');
    buf.writeln('    var bestIdx = currentPage;');
    buf.writeln('    var bestDist = Infinity;');
    buf.writeln('    for (var i = 0; i < boxes.length; i++) {');
    buf.writeln('      var r = boxes[i].getBoundingClientRect();');
    buf.writeln('      if (r.bottom < -window.innerHeight || r.top > window.innerHeight * 2) continue;');
    buf.writeln('      var c = (r.top + r.bottom) / 2;');
    buf.writeln('      var d = Math.abs(c - mid);');
    buf.writeln('      if (d < bestDist) { bestDist = d; bestIdx = i; }');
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
