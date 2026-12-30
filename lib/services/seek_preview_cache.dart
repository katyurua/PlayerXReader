part of 'seek_preview_service.dart';

extension _SeekPreviewCache on SeekPreviewService {
  /// 从已生成 JPEG 字节的 SOF0..SOF3 头快速提取输出宽高，用于锁定后续帧的固定 scale 滤镜。
  void _tryLockFixedScaleFromJpeg(Uint8List b) {
    return;
    if (b[0] != 0xFF || b[1] != 0xD8) return;
    int i = 2;
    while (i + 9 < b.length) {
      if (b[i] != 0xFF) break;
      final marker = b[i + 1];
      if (marker == 0xD9 || marker == 0xDA) break;
      if (marker >= 0xC0 && marker <= 0xC3) {
        final h = (b[i + 5] << 8) | b[i + 6];
        final w = (b[i + 7] << 8) | b[i + 8];
        if (w > 0 && h > 0 && (w % 2 == 0) && (h % 2 == 0)) {
          // Fixed scale lock removed; always use dynamic scale expression.
        }
        return;
      }
      if (i + 3 >= b.length) break;
      final segLen = (b[i + 2] << 8) | b[i + 3];
      if (segLen < 2) break;
      i += 2 + segLen;
    }
  }

  void _configureSchedule(int durationMs, SeekPreviewQuality quality) {
    _durationMs = durationMs;
    final durSec = durationMs / 1000.0;
    if (durSec <= 0) {
      _totalFrames = 0;
      _intervalSec = 1.0;
      return;
    }
    final (baseInterval, maxFrames) = _qualityParams(quality);
    if (durSec <= baseInterval * maxFrames) {
      _intervalSec = baseInterval;
      _totalFrames = (durSec / baseInterval).floor().clamp(1, maxFrames);
    } else {
      _intervalSec = durSec / maxFrames;
      _totalFrames = maxFrames;
    }
  }

  List<int> _buildHierarchicalOrder(int total) {
    if (total <= 0) return const [];
    final visited = Uint8List(total);
    final order = <int>[];
    int step = max(1, (total / 10).round());
    while (true) {
      for (int i = 0; i < total; i += step) {
        if (visited[i] == 0) {
          visited[i] = 1;
          order.add(i);
        }
      }
      if (step <= 1) break;
      step = step ~/ 2;
    }
    return order;
  }

  Future<void> _deleteLegacyLooseFrames(Directory videoDir) async {
    try {
      await for (final entity in videoDir.list(followLinks: false)) {
        if (entity is File) {
          final name = p.basename(entity.path);
          if (_parseFrameIndexFromFilename(name) != null) {
            await entity.delete().catchError((_) => entity);
          }
        }
      }
    } catch (e) {
      AppLogger.instance.log('SEEK_PREVIEW', '捕获异常(L585): $e');
    }
  }

  /// 异步非阻塞将当前内存帧打包为 Sprite Sheet JPEG 并原子替换旧文件。
  void _scheduleSpriteSheetPersist({
    required Directory videoDir,
    required Map<String, dynamic> manifestMeta,
    required Map<int, Uint8List> framesSnapshot,
    required String itemName,
    required String reason,
  }) {
    if (framesSnapshot.isEmpty) return;
    _lastPersistDirPath = videoDir.path;
    final copiedMeta = Map<String, dynamic>.from(manifestMeta);
    final isCurrentDir = _activeVideoDir?.path == videoDir.path;
    if (isCurrentDir) {
      _spriteStatusText = 'Sprite:保存中(${framesSnapshot.length})';
      _emitDebugStats();
    }

    _enqueueDiskWrite(() async {
      final sw = Stopwatch()..start();
      try {
        if (!await videoDir.exists()) {
          await videoDir.create(recursive: true);
        }
        final sortedKeys = framesSnapshot.keys.toList()..sort();
        final frameBytes = sortedKeys.map((k) => framesSnapshot[k]!).toList();
        final totalFrames = (copiedMeta['totalFrames'] as num?)?.toInt() ?? 0;

        final encoded = await _runEncodeSpriteSheet({
          'indices': sortedKeys,
          'frames': frameBytes,
          'quality': 82,
        });
        if (encoded == null) {
          AppLogger.instance.log(
            'PREVIEW',
            'Sprite Sheet 编码为空($itemName, reason=$reason)',
          );
          return;
        }

        final jpegBytes = encoded['jpeg'] as Uint8List;
        final slots = encoded['slots'] as List<int>;
        final spriteTmp = File(p.join(videoDir.path, '${SeekPreviewService._spriteFileName}.tmp'));
        final spriteFinal = File(p.join(videoDir.path, SeekPreviewService._spriteFileName));
        final manifestTmp =
            File(p.join(videoDir.path, '${SeekPreviewService._manifestFileName}.tmp'));
        final manifestFinal = File(p.join(videoDir.path, SeekPreviewService._manifestFileName));

        await spriteTmp.writeAsBytes(jpegBytes, flush: true);
        if (await spriteFinal.exists()) {
          await spriteFinal.delete().catchError((_) => spriteFinal);
        }
        await spriteTmp.rename(spriteFinal.path);

        copiedMeta['sprite'] = {
          'file': SeekPreviewService._spriteFileName,
          'cols': encoded['cols'],
          'rows': encoded['rows'],
          'tileW': encoded['tileW'],
          'tileH': encoded['tileH'],
          'slots': slots,
        };
        copiedMeta['complete'] = totalFrames > 0 && slots.length >= totalFrames;
        copiedMeta['lastAccessMs'] = DateTime.now().millisecondsSinceEpoch;

        await manifestTmp.writeAsString(jsonEncode(copiedMeta), flush: true);
        if (await manifestFinal.exists()) {
          await manifestFinal.delete().catchError((_) => manifestFinal);
        }
        await manifestTmp.rename(manifestFinal.path);

        await _deleteLegacyLooseFrames(videoDir);

        final mb = (jpegBytes.length / (1024 * 1024)).toStringAsFixed(2);
        AppLogger.instance.log(
          'PREVIEW',
          'Sprite Sheet 持久化完成($reason): $itemName, ${slots.length}/$totalFrames 帧, ${encoded['cols']}x${encoded['rows']}, ${mb}MB, 耗时=${sw.elapsedMilliseconds}ms',
        );
        if (_activeVideoDir?.path == videoDir.path) {
          _spriteStatusText = 'Sprite:已写盘(${slots.length}/$totalFrames)';
          _emitDebugStats();
        }
      } catch (e) {
        AppLogger.instance.log(
          'PREVIEW',
          'Sprite Sheet 持久化失败($reason, $itemName): $e',
        );
        if (_activeVideoDir?.path == videoDir.path) {
          _spriteStatusText = 'Sprite:写盘失败';
          _emitDebugStats();
        }
      } finally {
        if (_lastPersistDirPath == videoDir.path) {
          _lastPersistDirPath = null;
        }
      }
    });
  }

  void _enqueueDiskWrite(Future<void> Function() task) {
    _diskWriteChain = _diskWriteChain.then((_) => task()).catchError((_) {});
  }

  Future<void> _enforceDiskQuota(int maxCacheMb, {String? activeDirName}) async {
    final maxBytes = maxCacheMb * 1024 * 1024;
    if (maxBytes <= 0) return;
    try {
      final root = await SeekPreviewService._rootCacheDir();
      final entries = <({Directory dir, int bytes, int lastAccessMs})>[];
      int totalBytes = 0;

      await for (final entity in root.list(followLinks: false)) {
        if (entity is! Directory) continue;
        int dirBytes = 0;
        int lastAccessMs = 0;

        final mf = File(p.join(entity.path, SeekPreviewService._manifestFileName));
        if (await mf.exists()) {
          try {
            final j = jsonDecode(await mf.readAsString()) as Map<String, dynamic>;
            lastAccessMs = (j['lastAccessMs'] as num?)?.toInt() ?? 0;
          } catch (e) {
            AppLogger.instance.log('SEEK_PREVIEW', '捕获异常(L883): $e');
          }
        }
        if (lastAccessMs == 0) {
          lastAccessMs = (await entity.stat()).modified.millisecondsSinceEpoch;
        }

        await for (final f in entity.list(recursive: true, followLinks: false)) {
          if (f is File) {
            dirBytes += await f.length();
          }
        }
        totalBytes += dirBytes;
        entries.add((dir: entity, bytes: dirBytes, lastAccessMs: lastAccessMs));
      }

      if (totalBytes <= maxBytes) return;
      final targetBytes = (maxBytes * 0.9).round();
      entries.sort((a, b) => a.lastAccessMs.compareTo(b.lastAccessMs));

      for (final e in entries) {
        if (totalBytes <= targetBytes) break;
        if (activeDirName != null && p.basename(e.dir.path) == activeDirName) {
          continue;
        }
        await e.dir.delete(recursive: true).catchError((_) => e.dir);
        totalBytes -= e.bytes;
        AppLogger.instance.log(
          'PREVIEW',
          '预览缓存超限，LRU 清理旧目录: ${p.basename(e.dir.path)} (${(e.bytes / (1024 * 1024)).toStringAsFixed(1)} MB)',
        );
      }
    } catch (e) {
      AppLogger.instance.log('SEEK_PREVIEW', '捕获异常(L914): $e');
    }
  }
}
