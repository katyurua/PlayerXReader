import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'package:dart_smb2/dart_smb2.dart';
import 'smb_service.dart';

/// Local loopback HTTP server supporting Range requests so mpv (media_kit) and
/// native Android MediaMetadataRetriever (fc_native_video_thumbnail) can stream
/// and seek SMB2/SMB3 files without downloading the full video first.
class SmbStreamProxy {
  SmbStreamProxy._();
  static final SmbStreamProxy instance = SmbStreamProxy._();

  HttpServer? _server;
  int get port => _server?.port ?? 0;

  static const int _chunkSize = 128 * 1024; // 128 KB per SMB read for fast seek & abort

  Future<void> start() async {
    if (_server != null) return;
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server!.listen(_handleRequest, onError: (_) {});
  }

  String buildUrl({
    required String serverId,
    required String smbPath,
    required int size,
  }) {
    final encodedPath = Uri.encodeComponent(smbPath);
    final encodedId = Uri.encodeComponent(serverId);
    return 'http://127.0.0.1:$port/stream?serverId=$encodedId&path=$encodedPath&size=$size';
  }

  Future<void> _handleRequest(HttpRequest req) async {
    try {
      if (req.uri.path != '/stream') {
        req.response.statusCode = HttpStatus.notFound;
        await req.response.close();
        return;
      }

      final serverId = req.uri.queryParameters['serverId'];
      final smbPath = req.uri.queryParameters['path'];
      final sizeParam = int.tryParse(req.uri.queryParameters['size'] ?? '');

      if (serverId == null || smbPath == null) {
        req.response.statusCode = HttpStatus.badRequest;
        await req.response.close();
        return;
      }

      final pool = SmbService.instance.getCachedPool(serverId);
      if (pool == null) {
        req.response.statusCode = HttpStatus.serviceUnavailable;
        await req.response.close();
        return;
      }

      final totalSize = sizeParam ?? (await pool.stat(smbPath)).size;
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
        req.response.headers.set(HttpHeaders.contentRangeHeader, 'bytes */$totalSize');
        await req.response.close();
        return;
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

      int offset = start;
      while (offset <= end) {
        final toRead = min(_chunkSize, end - offset + 1);
        final bytes = await pool.readFileRange(
          smbPath,
          offset: offset,
          length: toRead,
        );
        if (bytes.isEmpty) break;
        req.response.add(bytes);
        offset += bytes.length;
      }
      await req.response.flush();
      await req.response.close();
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

  String _guessMimeType(String filePath) {
    final lower = filePath.toLowerCase();
    if (lower.endsWith('.mp4') || lower.endsWith('.m4v')) return 'video/mp4';
    if (lower.endsWith('.mkv')) return 'video/x-matroska';
    if (lower.endsWith('.webm')) return 'video/webm';
    if (lower.endsWith('.avi')) return 'video/x-msvideo';
    if (lower.endsWith('.mov')) return 'video/quicktime';
    if (lower.endsWith('.ts') || lower.endsWith('.m2ts')) return 'video/mp2t';
    return 'application/octet-stream';
  }
}
