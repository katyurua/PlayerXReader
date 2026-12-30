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

  Future<bool> _downloadRemoteItem(
    BrowserItem item,
    String outputPath,
  ) async {
    final serverId = item.smbServerId;
    if (serverId == null || serverId.isEmpty) {
      AppLogger.instance.log('MUSIC_CACHE', '远程文件缺少 serverId: ${item.path}');
      return false;
    }
    final url = SmbStreamProxy.instance.buildUrl(
      serverId: serverId,
      smbPath: item.path,
      size: item.size,
      isWebDav: item.sourceType == MediaSourceType.webdav,
    );
    final client = HttpClient();
    client.connectionTimeout = const Duration(seconds: 20);
    _activeHttpClients.add(client);
    final tmpFile = File('$outputPath.part');
    final sw = Stopwatch()..start();
    try {
      AppLogger.instance.log('MUSIC_CACHE', '开始下载远程文件: ${item.name} (${formatBytes(item.size)})');
      final req = await client.getUrl(Uri.parse(url));
      final resp = await req.close();
      if (resp.statusCode < 200 || resp.statusCode >= 300) {
        AppLogger.instance.log('MUSIC_CACHE', '下载失败 HTTP ${resp.statusCode}: ${item.name}');
        return false;
      }
      final sink = tmpFile.openWrite();
      int received = 0;
      await for (final chunk in resp) {
        if (_cancelRequested) {
          await sink.close();
          if (await tmpFile.exists()) await tmpFile.delete();
          return false;
        }
        sink.add(chunk);
        received += chunk.length;
      }
      await sink.flush();
      await sink.close();
      final outFile = File(outputPath);
      if (await outFile.exists()) await outFile.delete();
      await tmpFile.rename(outFile.path);
      sw.stop();
      AppLogger.instance.log(
        'MUSIC_CACHE',
        '远程文件下载完成: ${item.name} (${formatBytes(received)}, ${sw.elapsedMilliseconds}ms)',
      );
      return true;
    } catch (e) {
      AppLogger.instance.log('MUSIC_CACHE', '远程文件下载异常 ${item.name}: $e');
      if (await tmpFile.exists()) {
        try {
          await tmpFile.delete();
        } catch (e) {
          AppLogger.instance.log('MUSIC_CACHE', '捕获异常(L375): $e');
        }
      }
      return false;
    } finally {
      _activeHttpClients.remove(client);
      try {
        client.close();
      } catch (e) {
        AppLogger.instance.log('MUSIC_CACHE', '捕获异常(L382): $e');
      }
    }
  }

  Future<String> _decodeCueBytes(Uint8List bytes) async {
    if (Platform.isAndroid) {
      try {
        final res = await _channel.invokeMapMethod<String, dynamic>(
          'decodeCueBytes',
          {'bytes': bytes},
        );
        if (res != null && res['ok'] == true && res['text'] is String) {
          AppLogger.instance.log(
            'MUSIC_CACHE',
            'CUE 编码识别成功: charset=${res['charset']} bytes=${bytes.length}',
          );
          return res['text'] as String;
        }
      } catch (e) {
        AppLogger.instance.log('MUSIC_CACHE', '原生 CUE 编码识别失败，回退 UTF-8: $e');
      }
    }
    return utf8.decode(bytes, allowMalformed: true);
  }

  String _resolveInputUriForJob(_TranscodeJob job) {
    if (job.directLocalPath != null && job.directLocalPath!.isNotEmpty) {
      return job.directLocalPath!;
    }
    final remote = job.remoteItem!;
    if (remote.sourceType == MediaSourceType.local) {
      return remote.path;
    }
    return SmbStreamProxy.instance.buildUrl(
      serverId: remote.requireServerId(),
      smbPath: remote.path,
      size: remote.size,
      isWebDav: remote.sourceType == MediaSourceType.webdav,
    );
  }

  Future<({bool ok, ({double integrated, double truePeak, double lra})? loudness})> _runOpusTranscode(
    _TranscodeJob job,
    String outputPath, {
    required int bitrateKbps,
    required int perTaskThreads,
  }) async {
    if (_cancelRequested) return (ok: false, loudness: null);
    final inputUri = _resolveInputUriForJob(job);
    final args = <String>[
      '-y',
      '-hide_banner',
      '-nostdin',
      '-nostats',
      '-loglevel',
      'info',
    ];
    if (job.startMs != null && job.startMs! > 0) {
      args.addAll(['-ss', CueTrack.formatSeconds(job.startMs!)]);
    }
    if (job.endMs != null && job.endMs! > (job.startMs ?? 0)) {
      args.addAll(['-to', CueTrack.formatSeconds(job.endMs!)]);
    }
    args.addAll([
      '-i',
      inputUri,
      '-vn',
      '-af',
      'ebur128=peak=true:framelog=quiet',
      '-c:a',
      'libopus',
      '-b:a',
      '${bitrateKbps}k',
      '-vbr',
      'on',
      '-compression_level',
      '10',
      '-threads',
      '$perTaskThreads',
    ]);
    if (job.copyMetadataFromInput) {
      args.addAll(['-map_metadata', '0']);
    } else {
      args.addAll(['-map_metadata', '-1']);
    }
    job.metadata.forEach((k, v) {
      if (v.isNotEmpty) {
        args.addAll(['-metadata', '$k=$v']);
      }
    });
    args.add(outputPath);

    final sw = Stopwatch()..start();
    AppLogger.instance.log(
      'MUSIC_CACHE',
      'FFmpeg 开始转码: "${job.outputFileName}" bitrate=${bitrateKbps}k threads=$perTaskThreads startMs=${job.startMs} endMs=${job.endMs}',
    );

    int? trackedSessionId;
    try {
      final completer = Completer<FFmpegSession>();
      final session = await FFmpegKit.executeWithArgumentsAsync(
        args,
        (completedSession) {
          if (!completer.isCompleted) {
            completer.complete(completedSession);
          }
        },
      );
      trackedSessionId = session.getSessionId();
      if (trackedSessionId != null) {
        _activeSessionIds.add(trackedSessionId);
      }
      if (_cancelRequested && trackedSessionId != null) {
        unawaited(FFmpegKit.cancel(trackedSessionId).catchError((_) {}));
        return (ok: false, loudness: null);
      }

      final done = await completer.future;
      final rc = await done.getReturnCode();
      final logs = await done.getAllLogsAsString() ?? '';
      sw.stop();
      if (ReturnCode.isSuccess(rc)) {
        final f = File(outputPath);
        final outSize = await f.exists() ? await f.length() : 0;
        final loudness = AudioLoudnessService.parseEbur128Output(logs);
        AppLogger.instance.log(
          'MUSIC_CACHE',
          'FFmpeg 转码成功: "${job.outputFileName}" (${formatBytes(outSize)}, ${sw.elapsedMilliseconds}ms, ebur128=${loudness != null ? "${loudness.integrated.toStringAsFixed(1)}LUFS/${loudness.truePeak.toStringAsFixed(1)}dBTP" : "none"})',
        );
        return (ok: outSize > 0, loudness: loudness);
      } else if (ReturnCode.isCancel(rc)) {
        AppLogger.instance.log('MUSIC_CACHE', 'FFmpeg 转码已取消: "${job.outputFileName}"');
        return (ok: false, loudness: null);
      } else {
        final tail = logs.length > 500 ? logs.substring(logs.length - 500) : logs;
        AppLogger.instance.log(
          'MUSIC_CACHE',
          'FFmpeg 转码失败: "${job.outputFileName}" rc=${rc?.getValue()} tail=$tail',
        );
        return (ok: false, loudness: null);
      }
    } catch (e) {
      AppLogger.instance.log('MUSIC_CACHE', 'FFmpeg 转码异常 "${job.outputFileName}": $e');
      return (ok: false, loudness: null);
    } finally {
      if (trackedSessionId != null) {
        _activeSessionIds.remove(trackedSessionId);
      }
    }
  }

  BrowserItem? _pickFolderCover(List<BrowserItem> items) {
    final images = items.where((e) => e.isImage).toList();
    if (images.isEmpty) return null;
    for (final name in ['cover', 'folder', 'front', 'album', 'albumart']) {
      for (final img in images) {
        if (img.baseNameWithoutExt.toLowerCase() == name) {
          return img;
        }
      }
    }
    return images.first;
  }

  Future<void> _processCover(
    BrowserItem coverItem,
    String stagingDir,
    String tmpWorkDir,
  ) async {
    final sw = Stopwatch()..start();
    String? localSrcPath;
    bool isTempSrc = false;
    if (coverItem.sourceType == MediaSourceType.local) {
      localSrcPath = coverItem.path;
    } else {
      final ext = coverItem.extension.isEmpty ? '.img' : coverItem.extension;
      final dlPath = p.join(tmpWorkDir, 'cover_src$ext');
      final ok = await _downloadRemoteItem(coverItem, dlPath);
      if (!ok) return;
      localSrcPath = dlPath;
      isTempSrc = true;
    }

    try {
      final srcFile = File(localSrcPath);
      if (!await srcFile.exists()) return;
      final srcSize = await srcFile.length();
      int shortEdge = 0;
      try {
        final headerBytes = await srcFile.openRead(0, 64 * 1024).fold<List<int>>(
          <int>[],
          (acc, chunk) => acc..addAll(chunk),
        );
        final dims = ComicDownscaleService.probeImageDimensions(Uint8List.fromList(headerBytes));
        if (dims != null) {
          shortEdge = dims.width < dims.height ? dims.width : dims.height;
        }
      } catch (e) {
        AppLogger.instance.log('MUSIC_CACHE', '捕获异常(L580): $e');
      }

      final needCompress = shortEdge > _maxCoverShortEdge || srcSize > _maxCoverBytes;
      AppLogger.instance.log(
        'MUSIC_CACHE',
        '封面检查: "${coverItem.name}" shortEdge=$shortEdge size=${formatBytes(srcSize)} needCompress=$needCompress',
      );

      if (needCompress && Platform.isAndroid) {
        final outWebp = p.join(stagingDir, 'cover.webp');
        final res = await _channel.invokeMapMethod<String, dynamic>(
          'compressCoverToWebp60',
          {
            'inputPath': localSrcPath,
            'outputPath': outWebp,
            'maxShortEdge': _maxCoverShortEdge,
            'quality': _coverQuality,
          },
        );
        if (res != null && res['ok'] == true) {
          sw.stop();
          AppLogger.instance.log(
            'MUSIC_CACHE',
            '封面已缩放并压缩为 cover.webp (q=$_coverQuality): ${formatBytes(srcSize)} -> ${formatBytes((res['sizeBytes'] as num?)?.toInt() ?? 0)} (${sw.elapsedMilliseconds}ms)',
          );
          return;
        }
        AppLogger.instance.log(
          'MUSIC_CACHE',
          '原生封面 WebP 压缩失败，回退原图复制: ${res?['error']}',
        );
      }

      // 原样复制（保持 cover.<ext> 命名，供 BrowserScreen 自动识别）
      final ext = coverItem.extension.isEmpty ? '.jpg' : coverItem.extension;
      final outPath = p.join(stagingDir, 'cover$ext');
      await srcFile.copy(outPath);
      AppLogger.instance.log(
        'MUSIC_CACHE',
        '封面直接复制: ${coverItem.name} -> cover$ext (${formatBytes(srcSize)})',
      );
    } finally {
      if (isTempSrc) {
        try {
          await File(localSrcPath).delete();
        } catch (e) {
          AppLogger.instance.log('MUSIC_CACHE', '捕获异常(L625): $e');
        }
      }
    }
  }

  /// 主入口：将指定音乐文件夹（支持 CUE 整轨拆分与普通音轨）并行转码缓存为本地 Opus。
  Future<CachedAlbumInfo?> cacheAlbumFolder(
    BrowserItem folder, {
    SmbServerConfig? server,
    int? bitrateKbps,
    int? concurrency,
  }) async {
    if (taskState.value.running) {
      throw StateError('已有音乐缓存任务正在运行，请等待完成或先取消');
    }

    final settings = await BrowserSettings.load();
    final targetBitrate = (bitrateKbps ?? settings.expCachedMusicBitrateKbps).clamp(64, 256);
    final targetConcurrency = (concurrency ?? settings.expCachedMusicConcurrency).clamp(1, 6);
    final perTaskThreads = targetConcurrency <= 1 ? 4 : (targetConcurrency <= 2 ? 2 : 1);

    _cancelRequested = false;
    final totalSw = Stopwatch()..start();
    final rootPath = await getRootPath();
    final albumId = _computeAlbumId(folder, server);
    final stagingDirPath = p.join(rootPath, '.staging_${albumId}_${DateTime.now().millisecondsSinceEpoch}');
    final tmpWorkDirPath = p.join(stagingDirPath, '.tmp_work');
    final finalDirPath = p.join(rootPath, albumId);

    void emit({
      required String phase,
      int completed = 0,
      int total = 0,
      String currentFile = '',
      int succeeded = 0,
      int failed = 0,
      String? error,
      bool running = true,
      bool cancelled = false,
    }) {
      taskState.value = MusicCacheTaskState(
        running: running,
        albumTitle: folder.name,
        phase: phase,
        completed: completed,
        total: total,
        currentFile: currentFile,
        succeeded: succeeded,
        failed: failed,
        error: error,
        cancelled: cancelled,
      );
    }

    emit(phase: '正在扫描目录…');
    AppLogger.instance.log(
      'MUSIC_CACHE',
      '启动专辑缓存: "${folder.name}" source=${folder.sourceType.name} bitrate=${targetBitrate}k concurrency=$targetConcurrency',
    );

    try {
      await Directory(tmpWorkDirPath).create(recursive: true);
      final items = await listFolderItems(folder, server: server);
      if (!isAlbumFolderMode2(items)) {
        throw StateError('该目录不符合专辑文件夹识别模式 2（需不含子文件夹、含音频且不含视频）');
      }

      final cueItems = items
          .where((e) => !e.isDirectory && e.extension == '.cue')
          .toList();
      final audioItems = items.where((e) => e.isAudio).toList();
      final lyricItems = items
          .where((e) => LyricsService.isLyricFile(e))
          .toList();
      final coverItem = _pickFolderCover(items);

      final jobs = <_TranscodeJob>[];
      final cueConsumedAudioPaths = <String>{};
      final tempDownloadedSourceFiles = <String, String>{};
      bool fromCue = false;

      // 1) 优先处理 CUE 整轨拆分
      if (cueItems.isNotEmpty) {
        emit(phase: '正在解析 CUE 分轨信息…');
        final audioByLowerName = <String, BrowserItem>{
          for (final a in audioItems) a.name.toLowerCase(): a,
        };

        for (final cueItem in cueItems) {
          if (_cancelRequested) break;
          Uint8List? cueBytes;
          if (cueItem.sourceType == MediaSourceType.local) {
            cueBytes = await File(cueItem.path).readAsBytes();
          } else {
            final dlCue = p.join(tmpWorkDirPath, 'cue_${cueItems.indexOf(cueItem)}.cue');
            final ok = await _downloadRemoteItem(cueItem, dlCue);
            if (ok) {
              cueBytes = await File(dlCue).readAsBytes();
              try {
                await File(dlCue).delete();
              } catch (e) {
                AppLogger.instance.log('MUSIC_CACHE', '捕获异常(L725): $e');
              }
            }
          }
          if (cueBytes == null) continue;
          final cueText = await _decodeCueBytes(cueBytes);
          final sheet = CueParser.parse(cueText, fallbackAlbumTitle: folder.name);
          if (sheet.tracks.isEmpty) {
            AppLogger.instance.log('MUSIC_CACHE', 'CUE 无有效音轨: ${cueItem.name}');
            continue;
          }

          // 校验 CUE 引用的音频文件是否存在；远程文件仅下载一次到临时目录再本地并行切片！
          final uniqueSources = sheet.referencedSourceFiles;
          final resolvedLocalForCue = <String, String>{};
          bool allFound = true;
          for (final srcName in uniqueSources) {
            final match = audioByLowerName[srcName.toLowerCase()];
            if (match == null) {
              AppLogger.instance.log(
                'MUSIC_CACHE',
                'CUE 引用的源音频未找到: "$srcName" (cue=${cueItem.name})',
              );
              allFound = false;
              continue;
            }
            cueConsumedAudioPaths.add(match.path);
            if (match.sourceType == MediaSourceType.local) {
              resolvedLocalForCue[srcName.toLowerCase()] = match.path;
            } else if (tempDownloadedSourceFiles.containsKey(match.path)) {
              resolvedLocalForCue[srcName.toLowerCase()] =
                  tempDownloadedSourceFiles[match.path]!;
            } else {
              emit(
                phase: '正在下载整轨源文件…',
                currentFile: match.name,
              );
              final ext = match.extension.isEmpty ? '.bin' : match.extension;
              final localTemp = p.join(
                tmpWorkDirPath,
                'cue_src_${tempDownloadedSourceFiles.length}$ext',
              );
              final ok = await _downloadRemoteItem(match, localTemp);
              if (ok) {
                tempDownloadedSourceFiles[match.path] = localTemp;
                resolvedLocalForCue[srcName.toLowerCase()] = localTemp;
              } else {
                allFound = false;
              }
            }
          }
          if (_cancelRequested) break;

          final totalTracks = sheet.tracks.length;
          for (final track in sheet.tracks) {
            final localSrc = resolvedLocalForCue[track.sourceFileName.toLowerCase()];
            if (localSrc == null) continue;
            final trackNumStr = track.trackNumber.toString().padLeft(2, '0');
            final safeTitle = _sanitizeFileName(track.title);
            final meta = <String, String>{
              'title': track.title,
              'album': track.album,
              'track': '${track.trackNumber}/$totalTracks',
              if (track.performer.isNotEmpty) 'artist': track.performer,
              if (track.genre != null && track.genre!.isNotEmpty) 'genre': track.genre!,
              if (track.date != null && track.date!.isNotEmpty) 'date': track.date!,
            };
            jobs.add(_TranscodeJob(
              outputFileName: '$trackNumStr - $safeTitle.opus',
              directLocalPath: localSrc,
              startMs: track.startMs,
              endMs: track.endMs,
              metadata: meta,
              copyMetadataFromInput: false,
            ));
            fromCue = true;
          }
          AppLogger.instance.log(
            'MUSIC_CACHE',
            'CUE 解析完成: "${cueItem.name}" tracks=${sheet.tracks.length} allSourcesFound=$allFound',
          );
        }
      }

      // 2) 非 CUE 音轨
      for (final a in audioItems) {
        if (cueConsumedAudioPaths.contains(a.path)) continue;
        final safeBase = _sanitizeFileName(a.baseNameWithoutExt);
        jobs.add(_TranscodeJob(
          outputFileName: '$safeBase.opus',
          remoteItem: a,
          copyMetadataFromInput: true,
        ));
      }

      if (_cancelRequested) {
        await _cleanupDir(stagingDirPath);
        emit(running: false, cancelled: true, phase: '已取消');
        return null;
      }

      if (jobs.isEmpty) {
        throw StateError('未找到可转码的音频任务');
      }

      // 3) 并行转码 worker pool
      final queue = Queue<_TranscodeJob>.from(jobs);
      final totalJobs = jobs.length;
      int completed = 0;
      int succeeded = 0;
      int failed = 0;
      final usedOutputNames = <String>{};
      final transcodedLoudness = <String, ({double integrated, double truePeak, double lra})?>{};

      emit(
        phase: '正在转码 Opus (${targetBitrate}k · 并发 $targetConcurrency)…',
        completed: 0,
        total: totalJobs,
        currentFile: jobs.first.outputFileName,
      );

      Future<void> worker(int workerIdx) async {
        while (!_cancelRequested && queue.isNotEmpty) {
          final job = queue.removeFirst();
          var outName = job.outputFileName;
          if (!usedOutputNames.add(outName.toLowerCase())) {
            final base = p.basenameWithoutExtension(outName);
            outName = '${base}_$completed.opus';
            usedOutputNames.add(outName.toLowerCase());
          }
          final outPath = p.join(stagingDirPath, outName);
          final res = await _runOpusTranscode(
            job,
            outPath,
            bitrateKbps: targetBitrate,
            perTaskThreads: perTaskThreads,
          );
          if (_cancelRequested) break;
          if (res.ok) {
            succeeded++;
            transcodedLoudness[outName] = res.loudness;
          } else {
            failed++;
          }
          completed++;
          emit(
            phase: '正在转码 Opus (${targetBitrate}k · 并发 $targetConcurrency)…',
            completed: completed,
            total: totalJobs,
            currentFile: outName,
            succeeded: succeeded,
            failed: failed,
          );
        }
      }

      final activeWorkers = targetConcurrency.clamp(1, jobs.length);
      await Future.wait(List.generate(activeWorkers, worker));

      if (_cancelRequested) {
        await _cleanupDir(stagingDirPath);
        emit(running: false, cancelled: true, phase: '已取消');
        return null;
      }

      if (succeeded == 0) {
        throw StateError('全部音轨转码失败（共 $totalJobs 首）');
      }

      // 4) 封面处理（短边 > 1080 或 > 1MB 缩放到 1080p WebP 60）
      if (coverItem != null) {
        emit(
          phase: '正在处理专辑封面…',
          completed: completed,
          total: totalJobs,
          currentFile: coverItem.name,
          succeeded: succeeded,
          failed: failed,
        );
        await _processCover(coverItem, stagingDirPath, tmpWorkDirPath);
      }

      // 5) 直接复制歌词文件（.lrc / .elrc / .ttml）
      if (lyricItems.isNotEmpty) {
        emit(
          phase: '正在复制歌词文件…',
          completed: completed,
          total: totalJobs,
          succeeded: succeeded,
          failed: failed,
        );
        for (final lyric in lyricItems) {
          if (_cancelRequested) break;
          final outLyricPath = p.join(stagingDirPath, lyric.name);
          if (lyric.sourceType == MediaSourceType.local) {
            await File(lyric.path).copy(outLyricPath);
            AppLogger.instance.log('MUSIC_CACHE', '歌词直接复制: ${lyric.name}');
          } else {
            await _downloadRemoteItem(lyric, outLyricPath);
          }
        }
      }

      // 6) 删除临时工作目录（含 CUE 整轨下载缓存，绝不保留原整轨或 .cue）
      await _cleanupDir(tmpWorkDirPath);

      final measuredBytes = await _measureDirectoryBytes(stagingDirPath);
      final info = CachedAlbumInfo(
        albumId: albumId,
        dirPath: finalDirPath,
        title: folder.name,
        sourceType: folder.sourceType.name,
        smbServerId: server?.id ?? folder.smbServerId,
        smbShare: server?.share,
        sourceDirPath: folder.path,
        bitrateKbps: targetBitrate,
        trackCount: succeeded,
        createdAt: DateTime.now().millisecondsSinceEpoch,
        totalBytes: measuredBytes,
        fromCue: fromCue,
      );
      await File(p.join(stagingDirPath, _manifestFileName))
          .writeAsString(jsonEncode(info.toJson()));

      // 7) 原子替换目标专辑目录
      final finalDir = Directory(finalDirPath);
      if (await finalDir.exists()) {
        await finalDir.delete(recursive: true);
      }
      await Directory(stagingDirPath).rename(finalDirPath);

      // 8) 写入响度记录（优先复用转码单通道 ebur128 结果；缺失曲目自动并行补扫）
      emit(
        phase: '正在写入响度数据…',
        completed: totalJobs,
        total: totalJobs,
        succeeded: succeeded,
        failed: failed,
      );
      final missingLoudnessItems = <BrowserItem>[];
      int savedLoudnessCount = 0;
      for (final entry in transcodedLoudness.entries) {
        final finalTrackPath = p.join(finalDirPath, entry.key);
        final trackFile = File(finalTrackPath);
        if (!await trackFile.exists()) continue;
        final stat = await trackFile.stat();
        final cachedItem = BrowserItem(
          name: entry.key,
          path: finalTrackPath,
          isDirectory: false,
          size: stat.size,
          modified: stat.modified,
          sourceType: MediaSourceType.local,
        );
        final m = entry.value;
        if (m != null) {
          await AudioLoudnessService.instance.saveMeasuredRecord(
            cachedItem,
            integrated: m.integrated,
            truePeak: m.truePeak,
            lra: m.lra,
          );
          savedLoudnessCount++;
        } else {
          missingLoudnessItems.add(cachedItem);
        }
      }
      if (missingLoudnessItems.isNotEmpty) {
        AppLogger.instance.log(
          'MUSIC_CACHE',
          '部分曲目转码阶段未产出 ebur128，启动并行补扫响度: ${missingLoudnessItems.length} 首 (并发=$targetConcurrency)',
        );
        final q = Queue<BrowserItem>.from(missingLoudnessItems);
        Future<void> loudnessWorker() async {
          while (!_cancelRequested && q.isNotEmpty) {
            final item = q.removeFirst();
            final rec = await AudioLoudnessService.instance.scanItem(
              item,
              isCancelled: () => _cancelRequested,
              forceRescan: true,
            );
            if (rec != null) savedLoudnessCount++;
          }
        }
        await Future.wait(
          List.generate(targetConcurrency.clamp(1, missingLoudnessItems.length), (_) => loudnessWorker()),
        );
      }
      AppLogger.instance.log(
        'MUSIC_CACHE',
        '专辑响度落盘完成: "${folder.name}" $savedLoudnessCount/$succeeded 首已具备响度数据',
      );

      totalSw.stop();
      cacheVersion.value++;
      AppLogger.instance.log(
        'MUSIC_CACHE',
        '专辑缓存完成: "${folder.name}" 成功=$succeeded 失败=$failed 大小=${formatBytes(measuredBytes)} 耗时=${totalSw.elapsedMilliseconds}ms fromCue=$fromCue',
      );
      emit(
        running: false,
        phase: '缓存完成',
        completed: totalJobs,
        total: totalJobs,
        succeeded: succeeded,
        failed: failed,
      );
      return info;
    } catch (e) {
      await _cleanupDir(stagingDirPath);
      AppLogger.instance.log('MUSIC_CACHE', '专辑缓存失败 "${folder.name}": $e');
      emit(
        running: false,
        phase: '缓存失败',
        error: e.toString(),
      );
      rethrow;
    }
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
