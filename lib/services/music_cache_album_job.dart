part of 'music_cache_service.dart';

extension _MusicCacheAlbumJob on MusicCacheService {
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
    final albumId = MusicCacheService._computeAlbumId(folder, server);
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
            final safeTitle = MusicCacheService._sanitizeFileName(track.title);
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
        final safeBase = MusicCacheService._sanitizeFileName(a.baseNameWithoutExt);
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
      await File(p.join(stagingDirPath, MusicCacheService._manifestFileName))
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
        '专辑缓存完成: "${folder.name}" 成功=$succeeded 失败=$failed 大小=${MusicCacheService.formatBytes(measuredBytes)} 耗时=${totalSw.elapsedMilliseconds}ms fromCue=$fromCue',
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
}
