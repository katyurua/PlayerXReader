part of 'music_cache_service.dart';

extension _MusicCacheTranscode on MusicCacheService {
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
    IOSink? sink;
    var sinkClosed = false;
    try {
      AppLogger.instance.log('MUSIC_CACHE', '开始下载远程文件: ${item.name} (${MusicCacheService.formatBytes(item.size)})');
      final req = await client.getUrl(Uri.parse(url));
      final resp = await req.close();
      if (resp.statusCode < 200 || resp.statusCode >= 300) {
        AppLogger.instance.log('MUSIC_CACHE', '下载失败 HTTP ${resp.statusCode}: ${item.name}');
        return false;
      }
      final outSink = tmpFile.openWrite();
      sink = outSink;
      int received = 0;
      await for (final chunk in resp) {
        if (_cancelRequested) {
          sinkClosed = true;
          await outSink.close();
          if (await tmpFile.exists()) await tmpFile.delete();
          return false;
        }
        outSink.add(chunk);
        received += chunk.length;
      }
      await outSink.flush();
      sinkClosed = true;
      await outSink.close();
      final outFile = File(outputPath);
      if (await outFile.exists()) await outFile.delete();
      await tmpFile.rename(outFile.path);
      sw.stop();
      AppLogger.instance.log(
        'MUSIC_CACHE',
        '远程文件下载完成: ${item.name} (${MusicCacheService.formatBytes(received)}, ${sw.elapsedMilliseconds}ms)',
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
      if (sink != null && !sinkClosed) {
        try {
          await sink.close();
        } catch (e) {
          AppLogger.instance.log('MUSIC_CACHE', '关闭下载文件流失败 ${item.name}: $e');
        }
      }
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
        final res = await MusicCacheService._channel.invokeMapMethod<String, dynamic>(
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
          'FFmpeg 转码成功: "${job.outputFileName}" (${MusicCacheService.formatBytes(outSize)}, ${sw.elapsedMilliseconds}ms, ebur128=${loudness != null ? "${loudness.integrated.toStringAsFixed(1)}LUFS/${loudness.truePeak.toStringAsFixed(1)}dBTP" : "none"})',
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

      final needCompress = shortEdge > MusicCacheService._maxCoverShortEdge || srcSize > MusicCacheService._maxCoverBytes;
      AppLogger.instance.log(
        'MUSIC_CACHE',
        '封面检查: "${coverItem.name}" shortEdge=$shortEdge size=${MusicCacheService.formatBytes(srcSize)} needCompress=$needCompress',
      );

      if (needCompress && Platform.isAndroid) {
        final outWebp = p.join(stagingDir, 'cover.webp');
        final res = await MusicCacheService._channel.invokeMapMethod<String, dynamic>(
          'compressCoverToWebp60',
          {
            'inputPath': localSrcPath,
            'outputPath': outWebp,
            'maxShortEdge': MusicCacheService._maxCoverShortEdge,
            'quality': MusicCacheService._coverQuality,
          },
        );
        if (res != null && res['ok'] == true) {
          sw.stop();
          AppLogger.instance.log(
            'MUSIC_CACHE',
            '封面已缩放并压缩为 cover.webp (q=${MusicCacheService._coverQuality}): ${MusicCacheService.formatBytes(srcSize)} -> ${MusicCacheService.formatBytes((res['sizeBytes'] as num?)?.toInt() ?? 0)} (${sw.elapsedMilliseconds}ms)',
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
        '封面直接复制: ${coverItem.name} -> cover$ext (${MusicCacheService.formatBytes(srcSize)})',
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
}
