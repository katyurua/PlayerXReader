part of 'seek_preview_service.dart';

extension SeekPreviewWorkers on SeekPreviewService {
  Future<void> startForVideo({
    required BrowserItem item,
    required int durationMs,
    required SeekPreviewLevel level,
    SeekPreviewQuality quality = SeekPreviewQuality.performance,
    int maxCacheMb = 1024,
  }) async {
    await stopAndClear();
    _currentLevel = level;
    _currentQuality = quality;
    if (!item.isVideo || level == SeekPreviewLevel.off || durationMs <= 2000) {
      _statusText = level == SeekPreviewLevel.off ? '已关闭' : '无需预览';
      _emitDebugStats();
      return;
    }

    final isSmb = item.sourceType == MediaSourceType.smb;
    final useNativeAvio = Smb2AvioService.instance.canHandleItem(item);
    final avioEngineName = switch (item.sourceType) {
      MediaSourceType.smb => 'libsmb2+AVIO',
      MediaSourceType.local => 'Local+AVIO',
      MediaSourceType.webdav => 'WebDAV+AVIO',
    };
    _activeSmbItem = useNativeAvio ? item : null;
    final sid = ++_sessionId;
    _running = true;
    _avioExtractedCount = 0;
    _activeEngineLabel = useNativeAvio ? avioEngineName : 'FFmpeg';
    _statusText = '加载索引与缓存中';
    _addDebugLog('启动抽帧: ${useNativeAvio ? avioEngineName : "FFmpeg"}');
    AppLogger.instance.log(
      'PREVIEW',
      '启动参数: item=${item.name}, extraction=${useNativeAvio ? avioEngineName : "FFmpeg"}',
    );
    _emitDebugStats();

    // SMB bypasses the HTTP proxy; local/WebDAV keep src for optional FFmpegKit fallback.
    final String src = isSmb
        ? ''
        : (item.sourceType == MediaSourceType.local
            ? item.path
            : SmbStreamProxy.instance.buildUrl(
                serverId: item.requireServerId(),
                smbPath: item.path,
                size: item.size,
                isPreview: true,
                isWebDav: true,
              ));

    final rootDir = await SeekPreviewService._rootCacheDir();
    final dirName = CacheKeyUtils.safeFileStem(item.cacheKey);
    final videoDir = Directory(p.join(rootDir.path, dirName));
    _activeVideoDir = videoDir;
    _activeItemName = item.name;
    _dirtyForSpriteSheet = false;

    final remainingOrder = await _loadOrInitCache(
      videoDir: videoDir,
      item: item,
      durationMs: durationMs,
      quality: quality,
      sid: sid,
    );
    if (sid != _sessionId || !_running) return;

    unawaited(_enforceDiskQuota(maxCacheMb, activeDirName: dirName));

    if (remainingOrder.isEmpty) {
      _running = false;
      _statusText = '全部已由磁盘命中';
      _addDebugLog('全部 ${_memFrames.length} 帧均已命中，跳过抽帧');
      if (_dirtyForSpriteSheet && _activeManifestMeta != null) {
        _dirtyForSpriteSheet = false;
        _scheduleSpriteSheetPersist(
          videoDir: videoDir,
          manifestMeta: _activeManifestMeta!,
          framesSnapshot: Map<int, Uint8List>.from(_memFrames),
          itemName: item.name,
          reason: 'migrate_complete',
        );
      }
      return;
    }

    // Keep the worker count that was measured in the original 17 FPS build.
    // The native AVIO session serializes access to its reusable demuxer and
    // decoder; keeping the established queue depth avoids changing the
    // scheduler while we remove the Phase-2 I/O contention and seek overhead.
    final (workers, delayMs, startupDelayMs) = _levelParams(level);
    // Each native AVIO background preview worker uses its own independent
    // session key (#pw<id>) so multiple workers extract in true parallel.
    _activeSmbWorkerCount = useNativeAvio ? workers : 0;
    _statusText = '等待延迟启动(${startupDelayMs}ms)';
    _addDebugLog('延迟 ${startupDelayMs}ms 后启动 $workers 路');
    AppLogger.instance.log(
      'PREVIEW',
      '启动拖动预览(${useNativeAvio ? avioEngineName : "FFmpeg"}/${quality.name}/${level.name}, $workers路, 索引=固定间隔): ${item.name}, 总帧数=$_totalFrames, 待生成=${remainingOrder.length}',
    );

    await Future.delayed(Duration(milliseconds: startupDelayMs));
    if (sid != _sessionId || !_running) return;

    _extractStartMs = DateTime.now().millisecondsSinceEpoch;
    _statusText = _pausedForBuffering ? '缓冲让路暂停中' : '后台抽帧中';

    final tmp = await getTemporaryDirectory();
    // Native AVIO handles SMB, Local, and WebDAV directly with parallel workers;
    // keep FFmpeg streaming-batch mode only when native AVIO is unavailable.
    final isHybrid = !useNativeAvio && remainingOrder.length > 24;

    if (isHybrid) {
      final stage1 = remainingOrder.take(24).toList();
      final stage2Raw = remainingOrder.skip(24).toList();
      _pendingQueue
        ..clear()
        ..addAll(stage1);
      _statusText = '阶段1: 锚点抽帧(${stage1.length})';
      _emitDebugStats();

      await Future.wait(
        List.generate(
          workers,
          (wId) => _runWorker(
            sid: sid,
            workerId: wId,
            src: src,
            tmpDirPath: tmp.path,
            delayMs: delayMs,
            itemName: item.name,
            item: item,
          ),
        ),
      );
      if (sid != _sessionId || !_running) return;

      final stage2Remaining = stage2Raw
          .where((idx) => !_memFrames.containsKey(idx))
          .toList()
        ..sort();
      if (stage2Remaining.isNotEmpty) {
        _statusText = '阶段2: FFmpeg 连续批抽';
        _addDebugLog('进入 FFmpeg 流式批抽 (${stage2Remaining.length} 帧)');
        await _runFfmpegStreamStage2(
          sid: sid,
          src: src,
          tmpDirPath: tmp.path,
          targetIndices: stage2Remaining,
        );
        final missed = stage2Remaining
            .where((idx) => !_memFrames.containsKey(idx))
            .toList();
        if (missed.isNotEmpty && sid == _sessionId && _running) {
          _pendingQueue
            ..clear()
            ..addAll(missed);
          await Future.wait(
            List.generate(
              workers,
              (wId) => _runWorker(
                sid: sid,
                workerId: wId,
                src: src,
                tmpDirPath: tmp.path,
                delayMs: delayMs,
                itemName: item.name,
                item: item,
              ),
            ),
          );
        }
      }
    } else {
      _pendingQueue
        ..clear()
        ..addAll(remainingOrder);
      _emitDebugStats();
      await Future.wait(
        List.generate(
          workers,
          (wId) => _runWorker(
            sid: sid,
            workerId: wId,
            src: src,
            tmpDirPath: tmp.path,
            delayMs: delayMs,
            itemName: item.name,
            item: item,
          ),
        ),
      );
    }

    if (sid == _sessionId) {
      _running = false;
      _statusText = '全部生成完成';
      _addDebugLog('抽帧完成: ${_memFrames.length}/$_totalFrames 帧，异步合并 Sprite Sheet');
      if (_dirtyForSpriteSheet &&
          _memFrames.isNotEmpty &&
          _activeVideoDir != null &&
          _activeManifestMeta != null) {
        _dirtyForSpriteSheet = false;
        _scheduleSpriteSheetPersist(
          videoDir: _activeVideoDir!,
          manifestMeta: _activeManifestMeta!,
          framesSnapshot: Map<int, Uint8List>.from(_memFrames),
          itemName: item.name,
          reason: 'complete',
        );
      }
      unawaited(_enforceDiskQuota(maxCacheMb, activeDirName: dirName));
      AppLogger.instance.log(
        'PREVIEW',
        '预览抽帧结束: ${item.name}, 已缓存 ${_memFrames.length}/$_totalFrames 帧',
      );
    }
  }

  /// 阶段 2（FFmpeg 混合流式批抽）：
  /// 按连续时间段单次拉流输出 fps=1/interval 序列帧，同时边生成边读入内存（完成后统一打包 Sprite Sheet）。
  Future<void> _runFfmpegStreamStage2({
    required int sid,
    required String src,
    required String tmpDirPath,
    required List<int> targetIndices,
  }) async {
    if (targetIndices.isEmpty || _intervalSec <= 0) return;
    final batchDir = Directory(p.join(tmpDirPath, '_pxr_stream_s$sid'));
    if (await batchDir.exists()) {
      await batchDir.delete(recursive: true).catchError((_) => batchDir);
    }
    await batchDir.create(recursive: true);

    final startIdx = targetIndices.first;
    final endIdx = targetIndices.last;
    final startSec = startIdx * _intervalSec;
    final durSec = max(1.0, (endIdx - startIdx + 1) * _intervalSec);
    final fpsExpr = '1/${_intervalSec.toStringAsFixed(4)}';
    final scalePart =
        "scale='if(gte(iw,ih),240,-2)':'if(gte(iw,ih),-2,240)':flags=fast_bilinear,format=yuv420p";
    final outPattern = p.join(batchDir.path, 'f_%05d.jpg');

    final args = <String>[
      '-hide_banner',
      '-loglevel', 'error',
      '-fflags', '+nobuffer+discardcorrupt',
      '-flags2', 'fast',
      '-threads', '2',
      '-skip_loop_filter', 'all',
      '-skip_frame', 'nokey',
      '-noaccurate_seek',
      if (startSec > 0.2) ...['-ss', startSec.toStringAsFixed(2)],
      '-t', durSec.toStringAsFixed(2),
      '-i', src,
      '-an', '-sn', '-dn',
      '-vf', 'fps=$fpsExpr,$scalePart',
      '-strict', 'unofficial',
      '-q:v', '8',
      '-y',
      outPattern,
    ];

    final targetSet = targetIndices.toSet();
    int nextSeq = 1;
    bool scanBusy = false;
    bool ffmpegDone = false;
    final sw = Stopwatch()..start();

    String framePath(int seq) =>
        p.join(batchDir.path, 'f_${seq.toString().padLeft(5, '0')}.jpg');

    Future<void> scanProduced({bool flushLast = false}) async {
      if (scanBusy || !await batchDir.exists()) return;
      scanBusy = true;
      var updated = false;
      try {
        // Direct sequential probing + lookahead sentinel avoids full directory
        // list()/sort() scans on every poll tick and prevents partial JPEG reads.
        while (sid == _sessionId && _running) {
          final curFile = File(framePath(nextSeq));
          if (!await curFile.exists()) break;
          if (!flushLast && !await File(framePath(nextSeq + 1)).exists()) {
            break;
          }
          final mappedIdx = startIdx + nextSeq - 1;
          nextSeq++;
          if (!targetSet.contains(mappedIdx) || _memFrames.containsKey(mappedIdx)) {
            await curFile.delete().catchError((_) => curFile);
            continue;
          }
          try {
            final b = await curFile.readAsBytes();
            if (b.length > 300 && sid == _sessionId && _running) {
              _memFrames[mappedIdx] = b;
              _memoryBytes += b.length;
              _generatedCount++;
              _dirtyForSpriteSheet = true;
              _lastFrameMs = max(1, sw.elapsedMilliseconds ~/ max(1, _generatedCount));
              _totalExtractMs += _lastFrameMs;
              _tryLockFixedScaleFromJpeg(b);
              updated = true;
            }
          } catch (e) {
            AppLogger.instance.log('SEEK_PREVIEW', '捕获异常(L1214): $e');
          }
          await curFile.delete().catchError((_) => curFile);
        }
        if (updated || flushLast) {
          _emitDebugStats();
        }
      } finally {
        scanBusy = false;
      }
    }

    final poller = Timer.periodic(const Duration(milliseconds: 120), (_) {
      if (!ffmpegDone && sid == _sessionId && _running) {
        unawaited(scanProduced());
      }
    });

    try {
      await FFmpegKit.executeWithArguments(args);
    } finally {
      ffmpegDone = true;
      poller.cancel();
      if (sid == _sessionId && _running) {
        await scanProduced(flushLast: true);
      }
      if (await batchDir.exists()) {
        await batchDir.delete(recursive: true).catchError((_) => batchDir);
      }
    }
  }

  Future<void> _runWorker({
    required int sid,
    required int workerId,
    required String src,
    required String tmpDirPath,
    required int delayMs,
    required String itemName,
    BrowserItem? item,
  }) async {
    final outPath = p.join(tmpDirPath, '_pxr_seek_preview_w$workerId.jpg');
    final outFile = File(outPath);
    try {
      while (sid == _sessionId && _running && _pendingQueue.isNotEmpty) {
        while (_pausedForBuffering && sid == _sessionId && _running) {
          await Future.delayed(const Duration(milliseconds: 200));
        }
        if (sid != _sessionId || !_running || _pendingQueue.isEmpty) break;

        final idx = _pendingQueue.removeFirst();
        if (_memFrames.containsKey(idx)) continue;
        final tsMs = _frameRetryTargetMs[idx] ?? _timestampMsForIndex(idx);
        final sec = tsMs / 1000.0;
        final sw = Stopwatch()..start();
        Uint8List? bytes;
        int? decodedKeyframePtsMs;

        final isSmb = item?.sourceType == MediaSourceType.smb;
        final useAvio = item != null && Smb2AvioService.instance.canHandleItem(item);
        if (useAvio) {
          final avioRes = await Smb2AvioService.instance.extractKeyframe(
            item: item,
            targetMs: tsMs,
            maxEdge: 240,
            quality: 75,
            useBucket: false,
            latestWins: false,
            sessionSuffix: '#pw$workerId',
          );
          if (avioRes != null && avioRes.bytes.length > 300) {
            bytes = avioRes.bytes;
            decodedKeyframePtsMs = avioRes.keyframePtsMs;
            _avioExtractedCount++;
            _activeEngineLabel = avioRes.source == 'disk_l2'
                ? 'AVIO disk cache'
                : switch (item.sourceType) {
                    MediaSourceType.smb => 'libsmb2+AVIO',
                    MediaSourceType.local => 'Local+AVIO',
                    MediaSourceType.webdav => 'WebDAV+AVIO',
                  };
          }
        }
        if (bytes == null && !isSmb && src.isNotEmpty && sid == _sessionId && _running) {
          if (await outFile.exists()) {
            await outFile.delete().catchError((_) => outFile);
          }
          final vf =
              "scale='if(gte(iw,ih),240,-2)':'if(gte(iw,ih),-2,240)':flags=fast_bilinear,format=yuv420p";

          final args = <String>[
            '-hide_banner',
            '-loglevel', 'error',
            '-fflags', '+nobuffer+discardcorrupt',
            '-flags2', 'fast',
            '-threads', '2',
            '-probesize', '32768',
            '-analyzeduration', '50000',
            '-reinit_filter', '0',
            '-skip_loop_filter', 'all',
            '-skip_frame', 'nokey',
            '-noaccurate_seek',
            if (sec > 0.2) ...['-ss', sec.toStringAsFixed(2)],
            '-i', src,
            '-an', '-sn', '-dn',
            '-frames:v', '1',
            '-vf', vf,
            '-strict', 'unofficial',
            '-q:v', '8',
            '-y',
            outPath,
          ];

          final session = await FFmpegKit.executeWithArguments(args);
          if (sid != _sessionId || !_running) break;
          final rc = await session.getReturnCode();
          if (ReturnCode.isSuccess(rc) && await outFile.exists()) {
            final readBytes = await outFile.readAsBytes();
            if (readBytes.length > 300) {
              bytes = readBytes;
              _tryLockFixedScaleFromJpeg(readBytes);
            }
          }
        }

        sw.stop();
        if (sid != _sessionId || !_running) break;

        if (bytes != null) {
          _memFrames[idx] = bytes;
          _slotKeyframePtsMs[idx] = decodedKeyframePtsMs ?? tsMs;
          _frameRetryCounts.remove(idx);
          _frameRetryTargetMs.remove(idx);
          _frameForwardHops.remove(idx);
          _frameBackwardHops.remove(idx);
          _frameShiftBackward.remove(idx);
          _memoryBytes += bytes.length;
          _generatedCount++;
          _dirtyForSpriteSheet = true;
          _lastFrameMs = sw.elapsedMilliseconds;
          _totalExtractMs += _lastFrameMs;
          final kb = (bytes.length / 1024).toStringAsFixed(1);
          final tag = item?.sourceType == MediaSourceType.smb ? 'A' : 'F';
          _addDebugLog(
            '$tag$workerId #$idx (${sec.toStringAsFixed(1)}s) ${_lastFrameMs}ms ${kb}KB',
          );
        } else {
          _scheduleFrameRetry(
            idx: idx,
            failedTsMs: tsMs,
            workerId: workerId,
            elapsedMs: sw.elapsedMilliseconds,
            itemName: itemName,
          );
        }

        if (delayMs > 0) {
          await Future.delayed(Duration(milliseconds: delayMs));
        }
      }
    } catch (e) {
      if (sid == _sessionId) {
        _addDebugLog('W$workerId 异常: $e');
        AppLogger.instance.log('PREVIEW', 'Worker#$workerId 异常($itemName): $e');
      }
    } finally {
      if (await outFile.exists()) {
        await outFile.delete().catchError((_) => outFile);
      }
    }
  }
}
