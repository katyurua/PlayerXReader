part of 'thumbnail_service.dart';

extension _ThumbnailAudioExtract on ThumbnailService {
  Future<void> _acquireAudioSlot() async {
    if (_activeAudioCovers < 2) {
      _activeAudioCovers++;
      return;
    }
    final c = Completer<void>();
    _audioWaiters.add(c);
    await c.future;
  }

  void _releaseAudioSlot() {
    if (_audioWaiters.isNotEmpty) {
      final next = _audioWaiters.removeFirst();
      if (!next.isCompleted) next.complete();
    } else {
      _activeAudioCovers = (_activeAudioCovers - 1).clamp(0, 2);
    }
  }

  Future<Uint8List?> _runAudioCoverTask(BrowserItem item, int targetGen) async {
    final key = item.cacheKey;
    final sw = Stopwatch()..start();
    try {
      if (targetGen != _generation || _pausedForPlayback) return null;
      final diskBytes = await _readFromDisk(key);
      if (diskBytes != null && diskBytes.length > 500) {
        _putMemory(key, diskBytes);
        return diskBytes;
      }
      if (targetGen != _generation || _pausedForPlayback) return null;

      await _acquireAudioSlot();
      Uint8List? bytes;
      try {
        if (targetGen != _generation || _pausedForPlayback) return null;
        bytes = await _extractAudioCoverFast(
          item,
          targetGen: targetGen,
          allowDuringPlayback: false,
        );
      } finally {
        _releaseAudioSlot();
      }

      if (bytes != null && bytes.length > 500) {
        _failedKeys.remove(key);
        _putMemory(key, bytes);
        unawaited(_writeToDisk(key, bytes));
        AppLogger.instance.log(
          'THUMB',
          '音频封面成功: ${item.name} (${bytes.length ~/ 1024}KB, 耗时 ${sw.elapsedMilliseconds}ms)',
        );
        return bytes;
      }
      _failedKeys.add(key);
      return null;
    } catch (e) {
      AppLogger.instance.log('THUMB', '音频封面提取异常(${item.name}): $e');
      _failedKeys.add(key);
      return null;
    } finally {
      _inFlight.remove(key);
    }
  }

  /// 优先用纯 Dart 按需字节解析器提取 ID3v2 / FLAC / MP4 封面（仅读取几十 KB，毫秒级完成）；
  /// 仅当格式不在直解列表时才降级到轻量 FFmpeg 探测（严格限制探测字节数且关闭播放预读）。
  Future<bool> _isDecodableImage(Uint8List bytes) async {
    try {
      final codec = await ui.instantiateImageCodec(bytes);
      final frame = await codec.getNextFrame();
      frame.image.dispose();
      codec.dispose();
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<Uint8List?> _loadFolderCoverFallback(BrowserItem item) async {
    final coverItem = item.folderCoverItem;
    if (coverItem == null) return null;
    final coverKey = coverItem.cacheKey;
    final mem = _memoryCache[coverKey];
    if (mem != null && mem.length > 500) return mem;
    final disk = await _readFromDisk(coverKey);
    if (disk != null && disk.length > 500) {
      _putMemory(coverKey, disk);
      return disk;
    }
    if (_failedKeys.contains(coverKey)) return null;
    try {
      final bytes = await RemoteServerRepository.instance.readFileBytes(coverItem);
      if (bytes != null && bytes.length > 500 && await _isDecodableImage(bytes)) {
        _putMemory(coverKey, bytes);
        unawaited(_writeToDisk(coverKey, bytes));
        AppLogger.instance.log(
          'THUMB',
          '使用同目录独立封面兜底: ${coverItem.name} (${bytes.length ~/ 1024}KB)',
        );
        return bytes;
      }
      _failedKeys.add(coverKey);
    } catch (e) {
      AppLogger.instance.log('THUMB', '独立封面读取异常(${coverItem.name}): $e');
    }
    return null;
  }

  Future<Uint8List?> _extractAudioCoverFast(
    BrowserItem item, {
    required int targetGen,
    required bool allowDuringPlayback,
  }) async {
    final direct = await AudioCoverExtractor.extract(item);
    if (direct != null && direct.length > 500) {
      if (await _isDecodableImage(direct)) {
        return direct;
      }
      AppLogger.instance.log(
        'THUMB',
        '原图封面解码异常，降级为 FFmpeg 重编码兜底: ${item.name}',
      );
      final ff = await _extractAudioCoverWithFfmpeg(
        item,
        targetGen: targetGen,
        allowDuringPlayback: allowDuringPlayback,
      );
      if (ff != null && ff.length > 500) return ff;
    }
    final effExt = item.extension.isNotEmpty
        ? item.extension
        : p.extension(item.path).toLowerCase();
    if (!ThumbnailService._directParsedAudioExts.contains(effExt)) {
      final ff = await _extractAudioCoverWithFfmpeg(
        item,
        targetGen: targetGen,
        allowDuringPlayback: allowDuringPlayback,
      );
      if (ff != null && ff.length > 500) return ff;
    }
    return _loadFolderCoverFallback(item);
  }

  Future<Uint8List?> _extractAudioCoverWithFfmpeg(
    BrowserItem item, {
    required int targetGen,
    required bool allowDuringPlayback,
  }) async {
    if (!allowDuringPlayback &&
        (targetGen != _generation || _pausedForPlayback)) {
      return null;
    }
    final String src = item.sourceType == MediaSourceType.local
        ? item.path
        : SmbStreamProxy.instance.buildUrl(
            serverId: item.requireServerId(),
            smbPath: item.path,
            size: item.size,
            isThumbnail: true,
            isWebDav: item.sourceType == MediaSourceType.webdav,
          );

    final outFile = await _cacheFile(item.cacheKey);
    if (await outFile.exists()) await outFile.delete();

    final args = <String>[
      '-hide_banner',
      '-loglevel', 'warning',
      '-probesize', '262144',
      '-analyzeduration', '200000',
      '-i', src,
      '-map', '0:v:0',
      '-an', '-sn', '-dn',
      '-frames:v', '1',
      '-vf', "scale='min(480,iw)':-2,format=yuv420p",
      '-strict', 'unofficial',
      '-q:v', '3',
      '-y',
      outFile.path,
    ];
    final session = await FFmpegKit.executeWithArguments(args);
    final rc = await session.getReturnCode();
    if (ReturnCode.isSuccess(rc) && await outFile.exists()) {
      final bytes = await outFile.readAsBytes();
      if (bytes.length > 500) return bytes;
    }
    if (await outFile.exists()) {
      await outFile.delete().catchError((_) => outFile);
    }
    return null;
  }

  Future<Uint8List?> _runImageThumbTask(BrowserItem item, int targetGen) async {
    final key = item.cacheKey;
    try {
      if (targetGen != _generation || _pausedForPlayback) return null;
      final diskBytes = await _readFromDisk(key);
      if (diskBytes != null && diskBytes.length > 500) {
        _putMemory(key, diskBytes);
        return diskBytes;
      }
      if (targetGen != _generation || _pausedForPlayback) return null;
      await _acquireAudioSlot();
      Uint8List? bytes;
      try {
        if (targetGen != _generation || _pausedForPlayback) return null;
        bytes = await RemoteServerRepository.instance.readFileBytes(
          item,
          maxBytes: 20 * 1024 * 1024,
        );
      } finally {
        _releaseAudioSlot();
      }
      if (bytes != null && bytes.length > 500 && await _isDecodableImage(bytes)) {
        if (bytes.length > 256 * 1024 && Platform.isAndroid) {
          bytes = await ComicDownscaleService.instance.compressThumbnailNative(
                bytes,
                targetShortEdge: 320,
                quality: 80,
              ) ??
              bytes;
        }
        _failedKeys.remove(key);
        _putMemory(key, bytes);
        unawaited(_writeToDisk(key, bytes));
        return bytes;
      }
      _failedKeys.add(key);
      return null;
    } catch (e) {
      AppLogger.instance.log('THUMB', '图片缩略图读取异常(${item.name}): $e');
      _failedKeys.add(key);
      return null;
    } finally {
      _inFlight.remove(key);
    }
  }

  Future<Uint8List?> _runComicTask(
    BrowserItem item,
    int targetGen, {
    bool Function()? isCancelled,
  }) async {
    final key = item.cacheKey;
    final sw = Stopwatch()..start();
    bool aborted() =>
        targetGen != _generation ||
        _pausedForPlayback ||
        (isCancelled?.call() ?? false);
    try {
      if (aborted()) return null;
      final diskBytes = await _readFromDisk(key);
      final coverIdx = await ComicCoverIndexStore.instance.getValid(item);
      if (coverIdx != null && !coverIdx.isComic) {
        AppLogger.instance.log('THUMB', '命中非漫画指纹缓存，跳过: ${item.name}');
        return null;
      }
      if (diskBytes != null && diskBytes.length > 500 && coverIdx != null) {
        if (aborted()) return null;
        _putMemory(key, diskBytes);
        AppLogger.instance.log(
          'THUMB',
          '命中首页封面缓存(指纹校验通过，跳过ZIP索引): ${item.name} (${diskBytes.length} B)',
        );
        return diskBytes;
      }
      if (diskBytes != null && diskBytes.length > 500 && coverIdx == null) {
        AppLogger.instance.log(
          'THUMB',
          '首页封面指纹缺失或已变更，重新校验并刷新: ${item.name}',
        );
      }
      if (aborted()) return null;
      AppLogger.instance.log('THUMB', '提取漫画封面: ${item.name}');
      final bytes = await _extractComicCover(item, targetGen, isCancelled: isCancelled);
      if (aborted()) return null;
      if (bytes != null && bytes.length > 500) {
        _failedKeys.remove(key);
        _putMemory(key, bytes);
        unawaited(_writeToDisk(key, bytes));
        AppLogger.instance.log(
          'THUMB',
          '漫画封面成功: ${item.name} (${bytes.length ~/ 1024}KB, 耗时 ${sw.elapsedMilliseconds}ms)',
        );
        return bytes;
      }
      if (!aborted()) _failedKeys.add(key);
      return null;
    } catch (e) {
      AppLogger.instance.log('THUMB', '漫画封面提取异常(${item.name}): $e');
      if (!aborted()) _failedKeys.add(key);
      return null;
    } finally {
      _inFlight.remove(key);
    }
  }
}
