import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:fc_native_video_thumbnail/fc_native_video_thumbnail.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import '../models/browser_item.dart';
import 'smb_stream_proxy.dart';

class ThumbnailService {
  ThumbnailService._();
  static final ThumbnailService instance = ThumbnailService._();

  final _plugin = FcNativeVideoThumbnail();
  final _memoryCache = LinkedHashMap<String, Uint8List>();
  final _inFlight = <String, Future<Uint8List?>>{};
  static const int _maxMemoryItems = 150;

  // Limit concurrent native thumbnail extractions to keep scrolling smooth.
  int _activeWorkers = 0;
  static const int _maxWorkers = 2;
  final _waitQueue = Queue<Completer<void>>();

  Future<Uint8List?> getThumbnail(BrowserItem item) {
    if (!item.isVideo) return Future.value(null);
    final key = item.cacheKey;
    final mem = _memoryCache[key];
    if (mem != null) return Future.value(mem);

    return _inFlight.putIfAbsent(key, () async {
      try {
        final diskBytes = await _readFromDisk(key);
        if (diskBytes != null) {
          _putMemory(key, diskBytes);
          return diskBytes;
        }

        await _acquireSlot();
        try {
          final String src;
          final bool isUri;
          if (item.sourceType == MediaSourceType.local) {
            src = item.path;
            isUri = false;
          } else {
            src = SmbStreamProxy.instance.buildUrl(
              serverId: item.smbServerId!,
              smbPath: item.path,
              size: item.size,
            );
            isUri = true;
          }

          final bytes = await _plugin.saveThumbnailToBytes(
            srcFile: src,
            width: 320,
            height: 180,
            srcFileUri: isUri,
            format: 'jpeg',
            quality: 80,
          );
          if (bytes != null && bytes.isNotEmpty) {
            _putMemory(key, bytes);
            unawaited(_writeToDisk(key, bytes));
          }
          return bytes;
        } finally {
          _releaseSlot();
        }
      } catch (_) {
        return null;
      } finally {
        _inFlight.remove(key);
      }
    });
  }

  Future<void> _acquireSlot() async {
    if (_activeWorkers < _maxWorkers) {
      _activeWorkers++;
      return;
    }
    final c = Completer<void>();
    _waitQueue.add(c);
    await c.future;
  }

  void _releaseSlot() {
    if (_waitQueue.isNotEmpty) {
      final next = _waitQueue.removeFirst();
      next.complete();
    } else {
      _activeWorkers = (_activeWorkers - 1).clamp(0, _maxWorkers);
    }
  }

  void _putMemory(String key, Uint8List bytes) {
    if (_memoryCache.length >= _maxMemoryItems) {
      _memoryCache.remove(_memoryCache.keys.first);
    }
    _memoryCache[key] = bytes;
  }

  Future<File> _cacheFile(String key) async {
    final dir = await getTemporaryDirectory();
    final safeName = base64Url.encode(utf8.encode(key)).replaceAll('=', '');
    final thumbDir = Directory(p.join(dir.path, 'video_thumbs'));
    if (!await thumbDir.exists()) {
      await thumbDir.create(recursive: true);
    }
    return File(p.join(thumbDir.path, '$safeName.jpg'));
  }

  Future<Uint8List?> _readFromDisk(String key) async {
    try {
      final f = await _cacheFile(key);
      if (await f.exists()) {
        return await f.readAsBytes();
      }
    } catch (_) {}
    return null;
  }

  Future<void> _writeToDisk(String key, Uint8List bytes) async {
    try {
      final f = await _cacheFile(key);
      await f.writeAsBytes(bytes, flush: false);
    } catch (_) {}
  }
}
