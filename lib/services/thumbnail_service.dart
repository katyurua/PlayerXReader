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

class ThumbnailService {
  ThumbnailService._();
  static final ThumbnailService instance = ThumbnailService._();

  final _plugin = FcNativeVideoThumbnail();
  final _memoryCache = LinkedHashMap<String, Uint8List>();
  final _inFlight = <String, Future<Uint8List?>>{};
  static const int _maxMemoryItems = 200;

  // Serialize MPV thumbnail extraction on a single reused lightweight Player
  // to avoid spawning heavy native instances or saturating SMB bandwidth.
  Future<void> _mpvLock = Future.value();
  Player? _thumbPlayer;
  VideoController? _thumbController;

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

        Uint8List? bytes;
        if (item.sourceType == MediaSourceType.local) {
          // Local files: native MediaMetadataRetriever is near-instant.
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
          if (bytes == null || bytes.isEmpty) {
            bytes = await _extractWithMpvSerialized(item.path);
          }
        } else {
          // SMB files: directed container prewarm (MP4 moov / MKV SeekHead->Cues)
          // then reused 1MB-capped libmpv jumping straight to 50% keyframe.
          await SmbStreamProxy.instance.prewarmContainerIndex(
            serverId: item.smbServerId!,
            smbPath: item.path,
            totalSize: item.size,
          );
          final url = SmbStreamProxy.instance.buildUrl(
            serverId: item.smbServerId!,
            smbPath: item.path,
            size: item.size,
          );
          bytes = await _extractWithMpvSerialized(url);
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

  Future<Uint8List?> _extractWithMpvSerialized(String src) {
    final prev = _mpvLock;
    final completer = Completer<void>();
    _mpvLock = completer.future;
    return prev.then((_) => _extractWithMpv(src)).whenComplete(() {
      if (!completer.isCompleted) completer.complete();
    });
  }

  Future<void> _ensureMpv() async {
    if (_thumbPlayer != null && _thumbController != null) return;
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
      await native.setProperty('hwdec', 'mediacodec');
      await native.setProperty('start', '50%');
      await native.setProperty('hr-seek', 'no');
    }
    final controller = VideoController(player);
    await player.setVolume(0);
    _thumbPlayer = player;
    _thumbController = controller;
  }

  Future<Uint8List?> _extractWithMpv(String src) async {
    try {
      await _ensureMpv();
      final player = _thumbPlayer!;
      final controller = _thumbController!;

      // Wait for width > 0 (first frame decoded) without seeking into large files.
      final frameFuture = player.stream.width
          .firstWhere((w) => w != null && w > 0)
          .timeout(const Duration(seconds: 5));

      await player.open(Media(src), play: true);
      await frameFuture;
      await controller.waitUntilFirstFrameRendered
          .timeout(const Duration(seconds: 3));
      await player.pause();

      final shot = await player.screenshot(format: 'image/jpeg');
      await player.stop();
      return shot;
    } catch (_) {
      try {
        await _thumbPlayer?.stop();
      } catch (_) {}
      return null;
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
