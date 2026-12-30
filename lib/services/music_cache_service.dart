import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:ffmpeg_kit_flutter_new/ffmpeg_kit.dart';
import 'package:ffmpeg_kit_flutter_new/ffmpeg_session.dart';
import 'package:ffmpeg_kit_flutter_new/return_code.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../models/browser_item.dart';
import '../models/browser_settings.dart';
import '../models/smb_server.dart';
import 'app_logger.dart';
import 'audio_loudness_service.dart';
import 'comic_downscale_service.dart';
import 'cue_parser.dart';
import 'lyrics_service.dart';
import 'remote_server_repository.dart';
import 'smb_stream_proxy.dart';

part 'music_cache_transcode.dart';
part 'music_cache_album_job.dart';

List<({String name, String path, bool isDir, int size, int modMs})> _scanLocalFolderRawEntries(String targetPath) {
  final dir = Directory(targetPath);
  final out = <({String name, String path, bool isDir, int size, int modMs})>[];
  if (!dir.existsSync()) return out;
  for (final entity in dir.listSync(followLinks: false)) {
    final fp = entity.path;
    final slash = fp.lastIndexOf('/');
    final name = slash >= 0 ? fp.substring(slash + 1) : fp;
    if (BrowserItem.isHiddenSystemEntry(name, isDirectory: entity is Directory)) {
      continue;
    }
    try {
      final stat = entity.statSync();
      final isDir = stat.type == FileSystemEntityType.directory;
      out.add((
        name: name,
        path: fp,
        isDir: isDir,
        size: isDir ? 0 : stat.size,
        modMs: stat.modified.millisecondsSinceEpoch,
      ));
    } catch (e) {
      AppLogger.instance.log('MUSIC_CACHE', '捕获异常(L46): $e');
    }
  }
  return out;
}

class CachedAlbumInfo {
  final String albumId;
  final String dirPath;
  final String title;
  final String sourceType;
  final String? smbServerId;
  final String? smbShare;
  final String sourceDirPath;
  final int bitrateKbps;
  final int trackCount;
  final int createdAt;
  final int totalBytes;
  final bool fromCue;
  final String? coverPath;

  const CachedAlbumInfo({
    required this.albumId,
    required this.dirPath,
    required this.title,
    required this.sourceType,
    this.smbServerId,
    this.smbShare,
    required this.sourceDirPath,
    required this.bitrateKbps,
    required this.trackCount,
    required this.createdAt,
    required this.totalBytes,
    required this.fromCue,
    this.coverPath,
  });

  factory CachedAlbumInfo.fromJson(
    Map<String, dynamic> json,
    String dirPath, {
    String? coverPath,
    int? measuredBytes,
  }) {
    return CachedAlbumInfo(
      albumId: json['albumId'] as String? ?? p.basename(dirPath),
      dirPath: dirPath,
      title: json['title'] as String? ?? p.basename(dirPath),
      sourceType: json['sourceType'] as String? ?? 'local',
      smbServerId: json['smbServerId'] as String?,
      smbShare: json['smbShare'] as String?,
      sourceDirPath: json['sourceDirPath'] as String? ?? '',
      bitrateKbps: (json['bitrateKbps'] as num?)?.toInt() ?? 128,
      trackCount: (json['trackCount'] as num?)?.toInt() ?? 0,
      createdAt: (json['createdAt'] as num?)?.toInt() ?? 0,
      totalBytes: measuredBytes ?? (json['totalBytes'] as num?)?.toInt() ?? 0,
      fromCue: json['fromCue'] as bool? ?? false,
      coverPath: coverPath,
    );
  }

  Map<String, dynamic> toJson() => {
        'albumId': albumId,
        'title': title,
        'sourceType': sourceType,
        'smbServerId': smbServerId,
        'smbShare': smbShare,
        'sourceDirPath': sourceDirPath,
        'bitrateKbps': bitrateKbps,
        'trackCount': trackCount,
        'createdAt': createdAt,
        'totalBytes': totalBytes,
        'fromCue': fromCue,
      };
}

class MusicCacheTaskState {
  final bool running;
  final String albumTitle;
  final String phase;
  final int completed;
  final int total;
  final String currentFile;
  final int succeeded;
  final int failed;
  final String? error;
  final bool cancelled;

  const MusicCacheTaskState({
    this.running = false,
    this.albumTitle = '',
    this.phase = '',
    this.completed = 0,
    this.total = 0,
    this.currentFile = '',
    this.succeeded = 0,
    this.failed = 0,
    this.error,
    this.cancelled = false,
  });

  double get progressRatio => total > 0 ? (completed / total).clamp(0.0, 1.0) : 0.0;
}

class _TranscodeJob {
  final String outputFileName;
  final String? directLocalPath;
  final BrowserItem? remoteItem;
  final int? startMs;
  final int? endMs;
  final Map<String, String> metadata;
  final bool copyMetadataFromInput;

  const _TranscodeJob({
    required this.outputFileName,
    this.directLocalPath,
    this.remoteItem,
    this.startMs,
    this.endMs,
    this.metadata = const {},
    this.copyMetadataFromInput = true,
  });
}

class MusicCacheService {
  MusicCacheService._();
  static final MusicCacheService instance = MusicCacheService._();

  static const _channel = MethodChannel('com.katyurua.playerxreader/music_cache_native');
  static const _rootFolderName = 'cached_music';
  static const _manifestFileName = 'manifest.json';
  static const _maxCoverShortEdge = 1080;
  static const _maxCoverBytes = 1024 * 1024; // 1 MB
  static const _coverQuality = 60;

  final ValueNotifier<MusicCacheTaskState> taskState =
      ValueNotifier<MusicCacheTaskState>(const MusicCacheTaskState());
  final ValueNotifier<int> cacheVersion = ValueNotifier<int>(0);

  String? _cachedRootPath;
  bool _cancelRequested = false;
  final Set<int> _activeSessionIds = <int>{};
  final Set<HttpClient> _activeHttpClients = <HttpClient>{};

  Future<String> getRootPath() async {
    if (_cachedRootPath != null) return _cachedRootPath!;
    final supportDir = await getApplicationSupportDirectory();
    final root = Directory(p.join(supportDir.path, _rootFolderName));
    if (!await root.exists()) {
      await root.create(recursive: true);
    }
    _cachedRootPath = root.path;
    return root.path;
  }

  /// 同步判断路径是否位于【缓存的音乐】目录内（初始化缓存根路径后立即可用）。
  bool isCachedMusicPath(String path) {
    if (path.isEmpty) return false;
    final normalized = path.replaceAll('\\', '/');
    final root = _cachedRootPath?.replaceAll('\\', '/');
    if (root != null && root.isNotEmpty) {
      return normalized == root || normalized.startsWith('$root/');
    }
    return normalized.contains('/$_rootFolderName/') ||
        normalized.endsWith('/$_rootFolderName');
  }

  Future<void> ensureRootInitialized() async {
    await getRootPath();
  }

  /// 复用专辑文件夹识别模式 2：不含子文件夹、含有音频文件且不含视频文件。
  bool isAlbumFolderMode2(List<BrowserItem> items) {
    final hasSubDir = items.any((e) => e.isDirectory);
    if (hasSubDir) return false;
    final hasAudio = items.any((e) => e.isAudio);
    final hasVideo = items.any((e) => e.isVideo);
    return hasAudio && !hasVideo;
  }

  static String formatBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    if (bytes < 1024 * 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
  }

  static String _sanitizeFileName(String name) {
    var s = name.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_').trim();
    s = s.replaceAll(RegExp(r'\s+'), ' ');
    if (s.isEmpty) s = 'Track';
    if (s.length > 140) s = s.substring(0, 140).trim();
    return s;
  }

  static String _computeAlbumId(BrowserItem folder, SmbServerConfig? server) {
    final rawKey = '${folder.sourceType.name}|${server?.id ?? folder.smbServerId ?? ''}|${server?.share ?? ''}|${folder.path}';
    // FNV-1a 64-bit hash -> hex
    int hash = 0x811c9dc5;
    for (final unit in utf8.encode(rawKey)) {
      hash ^= unit;
      hash = (hash * 0x01000193) & 0x7fffffff;
    }
    final safeBase = _sanitizeFileName(folder.name).replaceAll(' ', '_');
    final shortName = safeBase.length > 36 ? safeBase.substring(0, 36) : safeBase;
    return '${shortName}_${hash.toRadixString(16).padLeft(8, '0')}';
  }

  /// 列举文件夹内全部非隐藏条目（包含 `.cue`、`.lrc`、`.elrc`、`.ttml`）。
  Future<List<BrowserItem>> listFolderItems(
    BrowserItem folder, {
    SmbServerConfig? server,
  }) async {
    if (folder.sourceType == MediaSourceType.local) {
      final targetPath = folder.path;
      final rawEntries = await compute(_scanLocalFolderRawEntries, targetPath);
      return rawEntries
          .map(
            (e) => BrowserItem(
              name: e.name,
              path: e.path,
              isDirectory: e.isDir,
              size: e.size,
              modified: DateTime.fromMillisecondsSinceEpoch(e.modMs),
              sourceType: MediaSourceType.local,
            ),
          )
          .toList();
    }

    final srv = server ??
        await RemoteServerRepository.instance.resolveServer(folder.smbServerId, null);
    if (srv == null) {
      throw StateError('无法解析远程服务器配置: ${folder.smbServerId}');
    }
    return RemoteServerRepository.instance.listDirectory(srv, folder.path);
  }

  /// 快速检查文件夹是否满足专辑识别模式 2。
  Future<bool> checkFolderIsMusicAlbumMode2(
    BrowserItem folder, {
    SmbServerConfig? server,
  }) async {
    if (!folder.isDirectory) return false;
    if (isCachedMusicPath(folder.path)) return false;
    try {
      final items = await listFolderItems(folder, server: server);
      final match = isAlbumFolderMode2(items);
      AppLogger.instance.log(
        'MUSIC_CACHE',
        '模式2检测 "${folder.name}": items=${items.length} dirs=${items.where((e) => e.isDirectory).length} audio=${items.where((e) => e.isAudio).length} video=${items.where((e) => e.isVideo).length} cue=${items.where((e) => !e.isDirectory && e.extension == '.cue').length} => $match',
      );
      return match;
    } catch (e) {
      AppLogger.instance.log('MUSIC_CACHE', '模式2检测失败 "${folder.name}": $e');
      return false;
    }
  }

  void cancelCurrentTask() {
    if (!taskState.value.running) return;
    _cancelRequested = true;
    AppLogger.instance.log('MUSIC_CACHE', '用户请求取消音乐缓存任务');
    for (final id in _activeSessionIds.toList()) {
      unawaited(FFmpegKit.cancel(id).catchError((_) {}));
    }
    for (final client in _activeHttpClients.toList()) {
      try {
        client.close(force: true);
      } catch (e) {
        AppLogger.instance.log('MUSIC_CACHE', '捕获异常(L315): $e');
      }
    }
    _activeHttpClients.clear();
  }


  Future<void> _cleanupDir(String path) async {
    try {
      final d = Directory(path);
      if (await d.exists()) {
        await d.delete(recursive: true);
      }
    } catch (e) {
      AppLogger.instance.log('MUSIC_CACHE', '捕获异常(L1050): $e');
    }
  }

  Future<int> _measureDirectoryBytes(String dirPath) async {
    final dir = Directory(dirPath);
    if (!await dir.exists()) return 0;
    int total = 0;
    try {
      await for (final entity in dir.list(recursive: true, followLinks: false)) {
        if (entity is File) {
          try {
            total += await entity.length();
          } catch (e) {
            AppLogger.instance.log('MUSIC_CACHE', '捕获异常(L1062): $e');
          }
        }
      }
    } catch (e) {
      AppLogger.instance.log('MUSIC_CACHE', '捕获异常(L1065): $e');
    }
    return total;
  }

  String? _findCoverPathSync(String dirPath) {
    final dir = Directory(dirPath);
    if (!dir.existsSync()) return null;
    for (final ext in const ['.webp', '.jpg', '.jpeg', '.png']) {
      final f = File(p.join(dirPath, 'cover$ext'));
      if (f.existsSync()) return f.path;
    }
    return null;
  }

  Future<List<CachedAlbumInfo>> listCachedAlbums() async {
    final rootPath = await getRootPath();
    final rootDir = Directory(rootPath);
    if (!await rootDir.exists()) return [];
    final out = <CachedAlbumInfo>[];
    await for (final entity in rootDir.list(followLinks: false)) {
      if (entity is! Directory) continue;
      final name = p.basename(entity.path);
      if (name.startsWith('.staging_') || name.startsWith('.')) continue;
      final manifestFile = File(p.join(entity.path, _manifestFileName));
      final bytes = await _measureDirectoryBytes(entity.path);
      final coverPath = _findCoverPathSync(entity.path);
      if (await manifestFile.exists()) {
        try {
          final json = jsonDecode(await manifestFile.readAsString())
              as Map<String, dynamic>;
          out.add(CachedAlbumInfo.fromJson(
            json,
            entity.path,
            coverPath: coverPath,
            measuredBytes: bytes,
          ));
          continue;
        } catch (e) {
          AppLogger.instance.log('MUSIC_CACHE', '捕获异常(L1102): $e');
        }
      }
      // 兜底：无 manifest 时也展示
      out.add(CachedAlbumInfo(
        albumId: name,
        dirPath: entity.path,
        title: name,
        sourceType: 'local',
        sourceDirPath: '',
        bitrateKbps: 128,
        trackCount: 0,
        createdAt: 0,
        totalBytes: bytes,
        fromCue: false,
        coverPath: coverPath,
      ));
    }
    out.sort((a, b) => b.createdAt.compareTo(a.createdAt));
    return out;
  }

  Future<int> getTotalCacheBytes() async {
    final rootPath = await getRootPath();
    return _measureDirectoryBytes(rootPath);
  }

  Future<void> deleteAlbums(List<String> albumIds) async {
    if (albumIds.isEmpty) return;
    final rootPath = await getRootPath();
    for (final id in albumIds) {
      final dir = Directory(p.join(rootPath, id));
      if (await dir.exists()) {
        await dir.delete(recursive: true);
        AppLogger.instance.log('MUSIC_CACHE', '已删除缓存专辑: $id');
      }
    }
    cacheVersion.value++;
  }
}
