import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

/// 独立后台 Isolate HTTP Range 代理（方案 A）：
/// 将 HttpServer 监听、Range 拆分、Socket 写入与背压刷新完全移出 Flutter UI 主 Isolate，
/// 仅在需要拉取后端字节块时通过 TransferableTypedData 零拷贝与主 Isolate 通信。
class IsolateHttpProxy {
  Isolate? _isolate;
  SendPort? _cmdPort;
  ReceivePort? _fetchPort;
  int _port = 0;

  int get port => _port;
  bool get isRunning => _isolate != null && _port > 0;

  Future<int> ensureStarted({
    required Future<Map<String, dynamic>> Function(Map<String, dynamic> req)
        onFetch,
  }) async {
    if (isRunning) return _port;
    stop();

    final initPort = ReceivePort();
    final fetchPort = ReceivePort();
    _fetchPort = fetchPort;

    fetchPort.listen((raw) async {
      if (raw is! Map) return;
      final replyPort = raw['replyPort'] as SendPort?;
      final reqId = raw['reqId'];
      if (replyPort == null) return;
      try {
        final payload = Map<String, dynamic>.from(raw);
        payload.remove('replyPort');
        final res = await onFetch(payload);
        final out = Map<String, dynamic>.from(res);
        final bytes = out.remove('bytes');
        if (bytes is Uint8List) {
          out['ttd'] = TransferableTypedData.fromList([bytes]);
        }
        out['reqId'] = reqId;
        replyPort.send(out);
      } catch (e) {
        replyPort.send({
          'reqId': reqId,
          'status': 502,
          'error': e.toString(),
        });
      }
    });

    _isolate = await Isolate.spawn(
      _proxyIsolateMain,
      [initPort.sendPort, fetchPort.sendPort],
      debugName: 'SmbProxyIsolate',
    );

    final initData = await initPort.first as List<dynamic>;
    initPort.close();
    _port = initData[0] as int;
    _cmdPort = initData[1] as SendPort;
    return _port;
  }

  void stop() {
    _cmdPort?.send('stop');
    _cmdPort = null;
    _isolate?.kill(priority: Isolate.immediate);
    _isolate = null;
    _fetchPort?.close();
    _fetchPort = null;
    _port = 0;
  }
}

Future<void> _proxyIsolateMain(List<dynamic> args) async {
  final initReply = args[0] as SendPort;
  final fetchSendPort = args[1] as SendPort;

  final cmdPort = ReceivePort();
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  initReply.send([server.port, cmdPort.sendPort]);

  final replyPort = ReceivePort();
  final pending = <int, Completer<Map<String, dynamic>>>{};
  int nextReqId = 1;

  replyPort.listen((msg) {
    if (msg is Map) {
      final id = msg['reqId'] as int?;
      if (id != null) {
        final c = pending.remove(id);
        if (c != null && !c.isCompleted) {
          c.complete(Map<String, dynamic>.from(msg));
        }
      }
    }
  });

  Future<Map<String, dynamic>> fetchFromMain(Map<String, dynamic> req) {
    final id = nextReqId++;
    final c = Completer<Map<String, dynamic>>();
    pending[id] = c;
    req['reqId'] = id;
    req['replyPort'] = replyPort.sendPort;
    fetchSendPort.send(req);
    return c.future.timeout(
      const Duration(seconds: 25),
      onTimeout: () {
        pending.remove(id);
        return {'status': 504};
      },
    );
  }

  cmdPort.listen((msg) async {
    if (msg == 'stop') {
      await server.close(force: true);
      replyPort.close();
      cmdPort.close();
    }
  });

  server.listen((HttpRequest req) async {
    try {
      final path = req.uri.path;
      if (path == '/comic_view' || path == '/comic_page') {
        final res = await fetchFromMain({
          'type': path,
          'query': req.uri.queryParameters,
        });
        final status = (res['status'] as num?)?.toInt() ?? 200;
        final contentType =
            res['contentType'] as String? ?? 'application/octet-stream';
        final ttd = res['ttd'] as TransferableTypedData?;
        final bytes = ttd?.materialize().asUint8List() ?? Uint8List(0);
        req.response.statusCode = status;
        req.response.headers.contentType = ContentType.parse(contentType);
        req.response.headers.contentLength = bytes.length;
        if (bytes.isNotEmpty) req.response.add(bytes);
        await req.response.close();
        return;
      }

      if (path != '/stream') {
        req.response.statusCode = HttpStatus.notFound;
        await req.response.close();
        return;
      }

      final q = req.uri.queryParameters;
      final serverId = q['serverId'] ?? '';
      final smbPath = q['path'] ?? '';
      final proto = q['proto'] ?? 'smb';
      final totalSize = int.tryParse(q['size'] ?? '') ?? 0;
      final isThumb = q['thumb'] == '1';

      if (totalSize <= 0) {
        req.response.statusCode = HttpStatus.ok;
        await req.response.close();
        return;
      }

      int start = 0;
      int end = totalSize - 1;
      bool isRange = false;
      final rangeHeader = req.headers.value(HttpHeaders.rangeHeader);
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
        if (end >= totalSize) end = totalSize - 1;
      }

      if (start > end || start >= totalSize) {
        req.response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
        req.response.headers
            .set(HttpHeaders.contentRangeHeader, 'bytes */$totalSize');
        await req.response.close();
        return;
      }

      if (isThumb && (end - start + 1) > 2 * 1024 * 1024) {
        end = start + 2 * 1024 * 1024 - 1;
        isRange = true;
      }

      final contentLength = end - start + 1;
      req.response.statusCode =
          isRange ? HttpStatus.partialContent : HttpStatus.ok;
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
      const chunkSize = 512 * 1024;
      while (offset <= end && !clientClosed) {
        final len = min(chunkSize, end - offset + 1);
        final res = await fetchFromMain({
          'type': '/stream_slice',
          'serverId': serverId,
          'path': smbPath,
          'proto': proto,
          'size': totalSize,
          'offset': offset,
          'length': len,
        });
        final ttd = res['ttd'] as TransferableTypedData?;
        final bytes = ttd?.materialize().asUint8List();
        if (bytes == null || bytes.isEmpty || clientClosed) break;
        req.response.add(bytes);
        offset += bytes.length;
      }
      if (!clientClosed) {
        await req.response.close();
      }
    } catch (_) {
      try {
        await req.response.close();
      } catch (e) {
        // ignore: avoid_print
        print('[ISOLATE_HTTP_PROXY] 捕获异常(L249): $e');
      }
    }
  }, onError: (_) {});
}
