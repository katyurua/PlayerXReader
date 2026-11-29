import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:fc_native_video_thumbnail/fc_native_video_thumbnail.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import '../models/browser_item.dart';
import 'smb_stream_proxy.dart';

class _MpvThumbWorker {
  final Player player;
  final VideoController controller;
  bool busy = false;

  _MpvThumbWorker(this.player, this.controller);
}

class ThumbnailService {
  ThumbnailService._();
  static final ThumbnailService instance = ThumbnailService._();

  final _plugin = FcNativeVideoThumbnail();
  final _memoryCache = LinkedHashMap<String, Uint8List>();
  final _inFlight = <String, Future<Uint8List?>>{};
  static const int _maxMemoryItems = 250;

  // Generation counter for immediate directory-leave cancellation.
  int _generation = 0;

  // Pool of 3 reused lightweight libmpv instances for fast parallel extraction.
  static const int _poolSize = 3;
  final List<_MpvThumbWorker> _workers = [];
  final Queue<Completer<_MpvThumbWorker>> _workerWaiters = Queue();

  /// Call when leaving or refreshing a directory to immediately abort pending thumbnails.
  void cancelPending() {
    _generation++;
    _inFlight.clear();
    for (final w in _workers) {
      if (w.busy) {
        unawaited(w.player.stop().catchError((_) {}));
      }
    }
  }

  Future<Uint8List?> getThumbnail(BrowserItem item, {int? generation}) {
    if (!item.isVideo) return Future.value(null);
    final targetGen = generation ?? _generation;
    if (targetGen != _generation) return Future.value(null);

    final key = item.cacheKey;
    final mem = _memoryCache[key];
    if (mem != null) return Future.value(mem);

    return _inFlight.putIfAbsent(key, () async {
      try {
        if (targetGen != _generation) return null;

        final diskBytes = await _readFromDisk(key);
        if (diskBytes != null) {
          _putMemory(key, diskBytes);
          return diskBytes;
        }
        if (targetGen != _generation) return null;

        Uint8List? bytes;
        if (item.sourceType == MediaSourceType.local) {
          try {
            bytes = await _plugin.saveThumbnailToBytes(
              srcFile: item.path,
              width: 320,
              height: 180,
              srcFileUri: false,
              format: 'jpeg',
              quality: 75,
            );
          } catch (_) {}
          if ((bytes == null || bytes.isEmpty) && targetGen == _generation) {
            bytes = await _extractWithPool(item.path, targetGen);
          }
        } else {
          if (targetGen != _generation) return null;
          await SmbStreamProxy.instance.prewarmContainerIndex(
            serverId: item.smbServerId!,
            smbPath: item.path,
            totalSize: item.size,
          );
          if (targetGen != _generation) return null;
          final url = SmbStreamProxy.instance.buildUrl(
            serverId: item.smbServerId!,
            smbPath: item.path,
            size: item.size,
          );
          bytes = await _extractWithPool(url, targetGen);
        }

        if (bytes != null && bytes.isNotEmpty) {
          _putMemory(key, bytes);
          unawaited(_writeToDisk(key, bytes));
        }
        return bytes;
      } catch (_) {
        return null;
      } finally {
        _inFlight.remove(key);
      }
    });
  }

  int get currentGeneration => _generation;

  Future<_MpvThumbWorker> _acquireWorker() async {
    for (final w in _workers) {
      if (!w.busy) {
        w.busy = true;
        return w;
      }
    }
    if (_workers.length < _poolSize) {
      final player = Player(
        configuration: const PlayerConfiguration(
          bufferSize: 1 * 1024 * 1024,
        ),
      );
      if (player.platform is NativePlayer) {
        final native = player.platform as NativePlayer;
        await native.setProperty('cache', 'no');
        await native.setProperty('demuxer-max-bytes', '1048576');
        await native.setProperty('demuxer-max-back-bytes', '0');
        await native.setProperty('aid', 'no');
        await native.setProperty('sid', 'no');
        // Software single-keyframe decode avoids MediaCodec init overhead per file.
        await native.setProperty('hwdec', 'no');
        await native.setProperty('vd-lavc-fast', 'yes');
        await native.setProperty('vd-lavc-skiploopfilter', 'all');
        await native.setProperty('vd-lavc-threads', '2');
        await native.setProperty('start', '50%');
        await native.setProperty('hr-seek', 'no');
      }
      final controller = VideoController(player);
      await player.setVolume(0);
      final worker = _MpvThumbWorker(player, controller);
      worker.busy = true;
      _workers.add(worker);
      return worker;
    }
    final c = Completer<_MpvThumbWorker>();
    _workerWaiters.add(c);
    return c.future;
  }

  void _releaseWorker(_MpvThumbWorker worker) {
    if (_workerWaiters.isNotEmpty) {
      final waiter = _workerWaiters.removeFirst();
      waiter.complete(worker);
    } else {
      worker.busy = false;
    }
  }

  Future<Uint8List?> _extractWithPool(String src, int targetGen) async {
    if (targetGen != _generation) return null;
    final worker = await _acquireWorker();
    try {
      if (targetGen != _generation) return null;
      await worker.player.open(Media(src), play: true);
      if (targetGen != _generation) {
        await worker.player.stop();
        return null;
      }
      await worker.controller.waitUntilFirstFrameRendered
          .timeout(const Duration(seconds: 4));
      if (targetGen != _generation) {
        await worker.player.stop();
        return null;
      }
      await worker.player.pause();
      final shot = await worker.player.screenshot(format: 'image/jpeg');
      await worker.player.stop();
      return shot;
    } catch (_) {
      try {
        await worker.player.stop();
      } catch (_) {}
      return null;
    } finally {
      _releaseWorker(worker);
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
