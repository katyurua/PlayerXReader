part of 'thumbnail_service.dart';

extension _ThumbnailPipeline on ThumbnailService {
  Future<void> _prepareAndEnqueueVideoTask({
    required BrowserItem item,
    required int targetGen,
    required int? forceAtMs,
    required Completer<Uint8List?> completer,
  }) async {
    final key = item.cacheKey;
    final sw = Stopwatch()..start();
    try {
      if (targetGen != _generation || _pausedForPlayback) {
        if (!completer.isCompleted) completer.complete(null);
        _inFlight.remove(key);
        return;
      }

      if (forceAtMs == null) {
        final diskBytes = await _readFromDisk(_videoDiskCacheKey(item));
        if (diskBytes != null && diskBytes.length > 500) {
          _putMemory(key, diskBytes);
          AppLogger.instance.log('THUMB', '命中磁盘缓存: ${item.name} (${diskBytes.length} B)');
          if (!completer.isCompleted) completer.complete(diskBytes);
          _inFlight.remove(key);
          return;
        }
      }

      if (targetGen != _generation || _pausedForPlayback) {
        if (!completer.isCompleted) completer.complete(null);
        _inFlight.remove(key);
        return;
      }

      final proxyPath = '${item.smbServerId ?? ""}|${item.path}';
      _keyToProxyPath[key] = proxyPath;
      _canceledProxyPaths.remove(proxyPath);
      _taskQueue.addLast(_ThumbTask(
        item: item,
        generation: targetGen,
        forceAtMs: forceAtMs,
        isFallback: false,
        completer: completer,
        stopwatch: sw,
      ));
      if (_expThumbScrollDebounceCancel) {
        _scrollDebounceTimer?.cancel();
        _scrollDebounceTimer = Timer(
          const Duration(milliseconds: 150),
          () => _pumpQueue(),
        );
      } else {
        _pumpQueue();
      }
    } catch (e) {
      AppLogger.instance.log('THUMB', '入队异常(${item.name}): $e');
      if (!completer.isCompleted) completer.complete(null);
      _inFlight.remove(key);
    }
  }

  void _pumpQueue() {
    final ps = PlaybackSettings.cached;
    if (ps != null) {
      _maxWorkers = ps.thumbnailConcurrency.clamp(1, 4);
        debugOverlayEnabled.value = ps.thumbDebugOverlay;
    }
    final bs = BrowserSettings.cached;
    if (bs != null) {
      syncExpOptions(bs);
    }
    _emitDebugStats();
    while (_taskQueue.isNotEmpty) {
      if (_activeWorkers >= _maxWorkers) break;
      final task = _taskQueue.removeFirst();
      _activeWorkers++;
      unawaited(_executeQueuedTask(task));
    }
  }

  Future<void> _executeQueuedTask(_ThumbTask task) async {
    final item = task.item;
    final key = item.cacheKey;
    final videoDiskKey = _videoDiskCacheKey(item);
    final targetGen = task.generation;
    bool requeued = false;

    try {
      if (targetGen != _generation ||
          _pausedForPlayback ||
          (!task.isFallback && !_visibleKeys.contains(key)) ||
          task.completer.isCompleted) {
        if (!task.completer.isCompleted) task.completer.complete(null);
        return;
      }

      final progress = await MediaHistoryService.instance.getProgress(key);
      // A normal library thumbnail is always taken at the middle of the file.
      // Playback history is not a thumbnail seek target; only forceAtMs (used
      // after leaving the player) is allowed to override the midpoint.
      final requestedAtMs = task.forceAtMs ?? 0;

      Uint8List? bytes;
      String actualEngine = 'FFmpeg';
      bool usedAvio = false;
      final isSmbAndroid =
          item.sourceType == MediaSourceType.smb && Platform.isAndroid;
      final useNativeAvio =
          Platform.isAndroid && Smb2AvioService.instance.canHandleItem(item);
      final avioLabel = switch (item.sourceType) {
        MediaSourceType.smb => 'libsmb2+AVIO',
        MediaSourceType.local => 'Local+AVIO',
        MediaSourceType.webdav => 'WebDAV+AVIO',
      };

      if (useNativeAvio) {
        // SMB, Local, and WebDAV all share the reusable C++ FFmpeg AVIO engine.
        // SMB has no fallback; Local/WebDAV fall back to FFmpegKit only if AVIO fails.
        int durationMs = progress.durationMs;
        if (durationMs <= 0) {
          final probeKey = '${item.sourceType.name}|${item.smbServerId ?? ''}|${item.path}|$targetGen';
          _activeSmbAvioItems[probeKey] = item;
          try {
            durationMs = await _probeSmbDurationMs(item, targetGen);
          } finally {
            _activeSmbAvioItems.remove(probeKey);
          }
          if (durationMs > 0) {
            unawaited(MediaHistoryService.instance.saveDuration(key, durationMs));
          }
        }

        final int? avioTargetMs = requestedAtMs > 0
            ? requestedAtMs
            : (durationMs > 0 ? (durationMs * 0.5).round() : null);

        if (avioTargetMs != null && targetGen == _generation && !_pausedForPlayback) {
          final avioKey = '${item.sourceType.name}|${item.smbServerId ?? ''}|${item.path}|$targetGen';
          _activeSmbAvioItems[avioKey] = item;
          Smb2AvioKeyframeResult? avioRes;
          try {
            avioRes = await Smb2AvioService.instance.extractKeyframe(
              item: item,
              targetMs: avioTargetMs,
              maxEdge: 320,
              quality: 80,
            );
          } finally {
            _activeSmbAvioItems.remove(avioKey);
          }
          if (avioRes != null && avioRes.bytes.length > 500) {
            bytes = avioRes.bytes;
            usedAvio = true;
            actualEngine = avioRes.source == 'disk_l2' ? 'AVIO(L2)' : avioLabel;
            if (avioRes.durationMs > 0 && progress.durationMs <= 0) {
              unawaited(MediaHistoryService.instance.saveDuration(key, avioRes.durationMs));
            }
          } else {
            _addDebugLog('$avioLabel抽帧失败: ${item.name}');
          }
        } else {
          _addDebugLog('AVIO无法确定目标时间，拒绝错误首帧: ${item.name}');
        }
      }

      if (!isSmbAndroid &&
          (bytes == null || bytes.length <= 500) &&
          targetGen == _generation &&
          !_pausedForPlayback) {
        // Local/WebDAV fall back seamlessly to FFmpegKit if native AVIO failed or was unavailable.
        bytes = await _extractWithFfmpeg(
          item,
          targetGen,
          atMs: requestedAtMs,
          knownDurationMs: progress.durationMs,
          isFallback: task.isFallback,
        );
        actualEngine = task.isFallback ? 'FFmpeg(兜底)' : 'FFmpeg';
      }

      if (bytes != null && bytes.length > 500) {
        _failedKeys.remove(key);
        _putMemory(key, bytes);
        unawaited(_writeToDisk(videoDiskKey, bytes, overwrite: task.forceAtMs != null));
        final costMs = task.stopwatch.elapsedMilliseconds;
        _lastExtractMs = costMs;
        _totalExtractMs += costMs;
        _lastEngineLabel = actualEngine;
        if (usedAvio) {
          _avioExtracted++;
        } else {
          _ffmpegExtracted++;
        }
        final sizeLabel = bytes.length >= 1024
            ? '${bytes.length ~/ 1024}KB'
            : '${bytes.length}B';
        _addDebugLog(
          '$actualEngine ${costMs}ms $sizeLabel ${item.name}',
        );
        AppLogger.instance.log(
          'THUMB',
          '$actualEngine 生成成功: ${item.name} ($sizeLabel, 耗时 ${costMs}ms)',
        );
        if (!task.completer.isCompleted) task.completer.complete(bytes);
      } else if (!isSmbAndroid &&
          !task.isFallback &&
          targetGen == _generation &&
          !_pausedForPlayback &&
          !task.completer.isCompleted) {
        requeued = true;
        _taskQueue.addLast(task.asFallback());
        AppLogger.instance.log(
          'THUMB',
          'FFmpeg 主方案失败，已加入 Fallback 队列末尾: ${item.name} (当前队列剩余 ${_taskQueue.length})',
        );
      } else {
        if (targetGen == _generation && !_pausedForPlayback) {
          _failedKeys.add(key);
          _failedCount++;
          _addDebugLog('失败: ${item.name}');
        }
        AppLogger.instance.log(
          'THUMB',
          'FFmpeg${task.isFallback ? "(Fallback)" : ""} 生成失败: ${item.name} (耗时 ${task.stopwatch.elapsedMilliseconds}ms)',
        );
        if (!task.completer.isCompleted) task.completer.complete(null);
      }
    } catch (e) {
      if (item.sourceType != MediaSourceType.smb &&
          !task.isFallback &&
          targetGen == _generation &&
          !_pausedForPlayback &&
          !task.completer.isCompleted) {
        requeued = true;
        _taskQueue.addLast(task.asFallback());
        AppLogger.instance.log(
          'THUMB',
          'FFmpeg 主方案异常(${item.name}) -> $e，已加入 Fallback 队列末尾',
        );
      } else {
        if (targetGen == _generation && !_pausedForPlayback) {
          _failedKeys.add(key);
        }
        AppLogger.instance.log(
          'THUMB',
          'FFmpeg${task.isFallback ? "(Fallback)" : ""} 生成异常: ${item.name} -> $e (耗时 ${task.stopwatch.elapsedMilliseconds}ms)',
        );
        if (!task.completer.isCompleted) task.completer.complete(null);
      }
    } finally {
      if (!requeued && targetGen == _generation) {
        _inFlight.remove(key);
      }
      _activeWorkers = (_activeWorkers - 1).clamp(0, _maxWorkers);
      _emitDebugStats();
      _pumpQueue();
    }
  }

  Future<Uint8List?> _extractComicCover(
    BrowserItem item,
    int targetGen, {
    bool Function()? isCancelled,
  }) async {
    bool aborted() =>
        targetGen != _generation ||
        _pausedForPlayback ||
        (isCancelled?.call() ?? false);
    Future<Uint8List?> tryNativeFirstPage(ZipImageEntry first) async {
      if (!_expComicThumbCompress ||
          !Platform.isAndroid ||
          item.sourceType != MediaSourceType.smb ||
          item.smbServerId == null ||
          item.smbServerId!.isEmpty) {
        return null;
      }
      if (first.compressionMethod != 0 && first.compressionMethod != 8) {
        return null;
      }
      final thumb = await Smb2NativeFsService.instance.readZipEntryThumb(
        serverId: item.requireServerId(),
        smbPath: item.path,
        localHeaderOffset: first.localHeaderOffset,
        compressedSize: first.compressedSize,
        uncompressedSize: first.uncompressedSize,
        compressionMethod: first.compressionMethod,
        targetShortEdge: 320,
        quality: 75,
      );
      if (aborted()) return null;
      if (thumb != null && thumb.length > 500) {
        return thumb;
      }
      return null;
    }

    StreamingZipReader? reader;
    try {
      if (aborted()) return null;

      // 优先使用独立的首页 ZIP 索引：指纹匹配时无需打开 StreamingZipReader 或解析完整中央目录。
      final cachedIdx = await ComicCoverIndexStore.instance.getValid(item);
      if (cachedIdx != null) {
        if (!cachedIdx.isComic) {
          AppLogger.instance.log('THUMB', '命中首页索引非漫画标记，跳过: ${item.name}');
          return null;
        }
        final cachedFirst = cachedIdx.firstEntry;
        if (cachedFirst != null) {
          final fastThumb = await tryNativeFirstPage(cachedFirst);
          if (aborted()) return null;
          if (fastThumb != null) {
            AppLogger.instance.log(
              'THUMB',
              '命中独立首页索引直通提取(跳过中央目录): ${item.name}',
            );
            return fastThumb;
          }
        }
      }

      if (aborted()) return null;
      reader = await StreamingZipReader.open(item);
      if (!reader.isValidComic || reader.entries.isEmpty) {
        AppLogger.instance.log('THUMB', '跳过非漫画 ZIP: ${item.name}');
        return null;
      }
      if (aborted()) return null;

      // 原生一体化直通：SMB ZIP 成员在 Native 层直接读取 -> 流式解压 -> 解码时缩放 -> 仅返回 320p JPEG
      // 避免解压整张原图回传 Dart，也避免把原图写入阅读器缓存。
      final nativeThumb = await tryNativeFirstPage(reader.entries.first);
      if (aborted()) return null;
      if (nativeThumb != null) {
        return nativeThumb;
      }

      if (aborted()) return null;
      final raw = await reader.getPage(0, prefetchNeighbors: false);
      if (aborted()) return null;
      if (raw != null && _expComicThumbCompress && Platform.isAndroid) {
        return await ComicDownscaleService.instance.compressThumbnailNative(
              raw,
              targetShortEdge: 320,
              quality: 75,
            ) ??
            raw;
      }
      return raw;
    } catch (e) {
      AppLogger.instance.log('THUMB', '漫画封面提取异常(${item.name}): $e');
      return null;
    } finally {
      await reader?.close();
    }
  }

  Future<int> _probeSmbDurationMs(BrowserItem item, int targetGen) async {
    if (targetGen != _generation || item.smbServerId == null) return 0;
    final durationMs = await Smb2AvioService.instance.probeDurationMs(item);
    if (targetGen != _generation) return 0;
    return durationMs;
  }

  Future<Uint8List?> _extractWithFfmpeg(
    BrowserItem item,
    int targetGen, {
    int atMs = 0,
    int knownDurationMs = 0,
    bool isFallback = false,
  }) async {
    final mediaCacheKey = item.cacheKey;
    final videoDiskKey = _videoDiskCacheKey(item);
    if (targetGen != _generation || _pausedForPlayback) return null;

    final String src;
    if (item.sourceType == MediaSourceType.local) {
      src = item.path;
    } else {
      final isWebDav = item.sourceType == MediaSourceType.webdav;
      final preSw = Stopwatch()..start();
      await SmbStreamProxy.instance.prewarmContainerIndex(
        serverId: item.requireServerId(),
        smbPath: item.path,
        totalSize: item.size,
        isWebDav: isWebDav,
      );
      AppLogger.instance.log(
        'THUMB',
        '容器索引预热完成: ${item.name} (${preSw.elapsedMilliseconds}ms)',
      );
      src = SmbStreamProxy.instance.buildUrl(
        serverId: item.requireServerId(),
        smbPath: item.path,
        size: item.size,
        isThumbnail: true,
        isWebDav: isWebDav,
      );
    }

    if (targetGen != _generation || _pausedForPlayback) return null;

    int durMs = knownDurationMs;
    if (durMs <= 0) {
      try {
        final infoSession = await FFprobeKit.getMediaInformationFromCommandArguments([
          '-v', 'quiet',
          '-probesize', isFallback ? '524288' : '65536',
          '-analyzeduration', isFallback ? '500000' : '0',
          '-print_format', 'json',
          '-show_format',
          src,
        ]);
        final info = infoSession.getMediaInformation();
        final durStr = info?.getDuration();
        final durSec = double.tryParse(durStr ?? '');
        if (durSec != null && durSec > 0) {
          durMs = (durSec * 1000).round();
          unawaited(MediaHistoryService.instance.saveDuration(mediaCacheKey, durMs));
        }
      } catch (e) {
        AppLogger.instance.log('THUMBNAIL_PIPELINE', '捕获异常(L422): $e');
      }
    }

    if (targetGen != _generation || _pausedForPlayback) return null;

    double seekSec = 0;
    if (atMs > 0) {
      seekSec = atMs / 1000.0;
    } else if (durMs > 0) {
      seekSec = (durMs * 0.5) / 1000.0;
    }

    if (seekSec <= 0) {
      AppLogger.instance.log(
        'THUMB',
        '无法取得视频时长，拒绝生成首帧伪缩略图: ${item.name}',
      );
      return null;
    }

    final outFile = await _cacheFile(videoDiskKey);
    if (await outFile.exists()) await outFile.delete();

    if (!isFallback) {
      final mainArgs = <String>[
        '-hide_banner',
        '-loglevel', 'warning',
        '-fflags', '+nobuffer+discardcorrupt',
        '-flags2', 'fast',
        '-threads', '2',
        '-probesize', _expThumbSlimFfmpeg ? '65536' : '131072',
        '-analyzeduration', _expThumbSlimFfmpeg ? '100000' : '200000',
        '-reinit_filter', '0',
        if (_expThumbSlimFfmpeg) ...['-discard', 'nokey'],
        '-skip_loop_filter', 'all',
        '-skip_frame', 'nokey',
        '-noaccurate_seek',
        if (seekSec > 0) ...['-ss', seekSec.toStringAsFixed(2)],
        '-i', src,
        '-an', '-sn', '-dn',
        '-frames:v', '1',
        '-vf',
        _expThumbSlimFfmpeg
            ? 'scale=320:-2:flags=fast_bilinear'
            : 'scale=320:-2:flags=fast_bilinear,format=yuv420p',
        '-strict', 'unofficial',
        '-q:v', '4',
        '-y',
        outFile.path,
      ];
      final session = await FFmpegKit.executeWithArguments(mainArgs);
      final rc = await session.getReturnCode();
      if (ReturnCode.isSuccess(rc) && await outFile.exists()) {
        final bytes = await outFile.readAsBytes();
        if (bytes.length > 500) return bytes;
      } else {
        final logs = await session.getAllLogsAsString();
        AppLogger.instance.log(
            'THUMB', 'FFmpeg 主方案返回失败(${item.name}) rc=${rc?.getValue()}: ${logs ?? ""}');
      }
      return null;
    }

    // Fallback 阶段 1：高兼容性解码（增大探测窗口、容错标志、允许非关键帧、禁止滤镜重初始化）
    final compatArgs = <String>[
      '-hide_banner',
      '-loglevel', 'warning',
      '-fflags', '+genpts+igndts+discardcorrupt',
      '-err_detect', 'ignore_err',
      '-probesize', '2097152',
      '-analyzeduration', '2000000',
      '-reinit_filter', '0',
      if (seekSec > 0) ...['-ss', seekSec.toStringAsFixed(2)],
      '-i', src,
      '-an', '-sn', '-dn',
      '-frames:v', '1',
      '-vf', 'scale=320:-2:flags=bilinear,format=yuv420p',
      '-strict', 'unofficial',
      '-q:v', '4',
      '-y',
      outFile.path,
    ];
    var session = await FFmpegKit.executeWithArguments(compatArgs);
    var rc = await session.getReturnCode();
    if (ReturnCode.isSuccess(rc) && await outFile.exists()) {
      final bytes = await outFile.readAsBytes();
      if (bytes.length > 500) return bytes;
    }

    if (targetGen != _generation || _pausedForPlayback) return null;

    // Fallback 阶段 2：保留目标时间 seek，改用输出侧 seek 精确解码。
    // 旧实现省略 seek 会把文件首帧当成有效缩略图，掩盖前两阶段的 seek 失败。
    final firstCompatLogs = await session.getAllLogsAsString();
    AppLogger.instance.log(
      'THUMB',
      'FFmpeg Fallback 阶段1失败(${item.name}) rc=${rc?.getValue()}，尝试输出侧Seek极限兜底: ${firstCompatLogs ?? ""}',
    );
    if (await outFile.exists()) await outFile.delete();

    final lastResortArgs = <String>[
      '-hide_banner',
      '-loglevel', 'warning',
      '-fflags', '+genpts+igndts+discardcorrupt',
      '-err_detect', 'ignore_err',
      '-probesize', '4194304',
      '-analyzeduration', '5000000',
      '-i', src,
      if (seekSec > 0) ...['-ss', seekSec.toStringAsFixed(2)],
      '-an', '-sn', '-dn',
      '-frames:v', '1',
      '-pix_fmt', 'yuv420p',
      '-strict', 'unofficial',
      '-q:v', '4',
      '-y',
      outFile.path,
    ];
    session = await FFmpegKit.executeWithArguments(lastResortArgs);
    rc = await session.getReturnCode();
    if (ReturnCode.isSuccess(rc) && await outFile.exists()) {
      final bytes = await outFile.readAsBytes();
      if (bytes.length > 500) return bytes;
    }

    final finalLogs = await session.getAllLogsAsString();
    AppLogger.instance.log(
      'THUMB',
      'FFmpeg Fallback 全部失败(${item.name}) rc=${rc?.getValue()}: ${finalLogs ?? ""}',
    );
    return null;
  }

  void _putMemory(String key, Uint8List bytes) {
    if (_memoryCache.length >= ThumbnailService._maxMemoryItems) {
      _memoryCache.remove(_memoryCache.keys.first);
    }
    _memoryCache[key] = bytes;
  }

  Future<Directory> _thumbDir() async {
    final dir = await getTemporaryDirectory();
    return Directory(p.join(dir.path, 'video_thumbs'));
  }

  Future<File> _cacheFile(String key) async {
    final thumbDir = await _thumbDir();
    final safeName = CacheKeyUtils.safeFileStem(key);
    if (!await thumbDir.exists()) {
      await thumbDir.create(recursive: true);
    }
    return File(p.join(thumbDir.path, '$safeName.jpg'));
  }

  // SMB v3 invalidates images generated by the retired Android retriever so
  // every SMB video thumbnail is regenerated through FFmpeg AVIO. Local and
  // WebDAV retain their midpoint-v2 cache because their extractor is unchanged.
  String _videoDiskCacheKey(BrowserItem item) => item.sourceType == MediaSourceType.smb
      ? 'video-smb-avio-v4|${item.cacheKey}'
      : 'video-midpoint-v2|${item.cacheKey}';

  Future<Uint8List?> _readFromDisk(String key) async {
    try {
      final f = await _cacheFile(key);
      if (await f.exists()) {
        return await f.readAsBytes();
      }
    } catch (e) {
      AppLogger.instance.log('THUMBNAIL_PIPELINE', '捕获异常(L588): $e');
    }
    return null;
  }

  Future<void> _writeToDisk(String key, Uint8List bytes, {bool overwrite = false}) async {
    try {
      final f = await _cacheFile(key);
      if (overwrite || !await f.exists()) {
        await f.writeAsBytes(bytes, flush: false);
      }
    } catch (e) {
      AppLogger.instance.log('THUMBNAIL_PIPELINE', '捕获异常(L598): $e');
    }
  }
}
