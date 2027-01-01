part of 'streaming_zip_reader.dart';

class _InflateWorkerPool {
  final int size;
  final List<_InflateWorker> _workers = [];
  int _next = 0;
  Future<void>? _initFuture;

  _InflateWorkerPool(this.size);

  Future<void> _ensureInit() {
    return _initFuture ??= () async {
      for (int i = 0; i < size; i++) {
        _workers.add(await _InflateWorker.spawn());
      }
    }();
  }

  Future<Uint8List> inflate(
    Uint8List compData, {
    bool useDartIoZlib = false,
  }) async {
    await _ensureInit();
    final idx = _next % _workers.length;
    _next++;
    var worker = _workers[idx];
    if (!worker.isAlive) {
      worker = await _InflateWorker.spawn();
      _workers[idx] = worker;
    }
    return worker.inflate(compData, useDartIoZlib: useDartIoZlib);
  }
}

class _InflateWorker {
  final SendPort _cmdPort;
  final ReceivePort _replyPort;
  final ReceivePort _errorPort;
  final ReceivePort _exitPort;
  final Map<int, Completer<Uint8List>> _pending = {};
  int _nextId = 1;
  bool _dead = false;

  bool get isAlive => !_dead;

  _InflateWorker._(
    this._cmdPort,
    this._replyPort,
    this._errorPort,
    this._exitPort,
  ) {
    _replyPort.listen((msg) {
      if (msg is! List || msg.length < 2) return;
      final id = msg[0] as int;
      final c = _pending.remove(id);
      if (c == null || c.isCompleted) return;
      if (msg[1] is String) {
        c.completeError(Exception(msg[1]));
      } else if (msg[1] is TransferableTypedData) {
        c.complete((msg[1] as TransferableTypedData).materialize().asUint8List());
      } else {
        c.complete(Uint8List(0));
      }
    });
    _errorPort.listen((err) {
      _failAll(StateError('Inflate isolate error: $err'));
    });
    _exitPort.listen((_) {
      _failAll(StateError('Inflate isolate exited unexpectedly'));
    });
  }

  void _failAll(Object error) {
    if (_dead) return;
    _dead = true;
    final entries = _pending.values.toList();
    _pending.clear();
    for (final c in entries) {
      if (!c.isCompleted) {
        c.completeError(error);
      }
    }
    _replyPort.close();
    _errorPort.close();
    _exitPort.close();
  }

  static Future<_InflateWorker> spawn() async {
    final initPort = ReceivePort();
    final replyPort = ReceivePort();
    final errorPort = ReceivePort();
    final exitPort = ReceivePort();
    await Isolate.spawn(
      _workerMain,
      [initPort.sendPort, replyPort.sendPort],
      onError: errorPort.sendPort,
      onExit: exitPort.sendPort,
    );
    final cmdPort = await initPort.first as SendPort;
    initPort.close();
    return _InflateWorker._(cmdPort, replyPort, errorPort, exitPort);
  }

  Future<Uint8List> inflate(
    Uint8List compData, {
    bool useDartIoZlib = false,
  }) {
    if (_dead) {
      return Future.error(StateError('Inflate isolate is no longer alive'));
    }
    final id = _nextId++;
    final c = Completer<Uint8List>();
    _pending[id] = c;
    try {
      _cmdPort.send([
        id,
        TransferableTypedData.fromList([compData]),
        useDartIoZlib,
      ]);
    } catch (e) {
      _pending.remove(id);
      c.completeError(e);
    }
    return c.future;
  }

  static void _workerMain(List<dynamic> args) {
    final initSend = args[0] as SendPort;
    final replySend = args[1] as SendPort;
    final cmdPort = ReceivePort();
    initSend.send(cmdPort.sendPort);

    cmdPort.listen((msg) {
      if (msg is! List || msg.length < 3) return;
      final id = msg[0] as int;
      final ttd = msg[1] as TransferableTypedData;
      final useDartIo = msg[2] as bool;
      try {
        final compData = ttd.materialize().asUint8List();
        Uint8List outBytes;
        if (useDartIo) {
          try {
            final out = ZLibCodec(raw: true).decoder.convert(compData);
            outBytes = out is Uint8List ? out : Uint8List.fromList(out);
          } catch (_) {
            final raw = ZLibDecoder(raw: true).convert(compData);
            outBytes = raw is Uint8List ? raw : Uint8List.fromList(raw);
          }
        } else {
          final raw = ZLibDecoder(raw: true).convert(compData);
          outBytes = raw is Uint8List ? raw : Uint8List.fromList(raw);
        }
        replySend.send([id, TransferableTypedData.fromList([outBytes])]);
      } catch (e) {
        replySend.send([id, e.toString()]);
      }
    });
  }
}

extension _StreamingZipCacheAndCd on StreamingZipReader {
  Future<void> _loadOrReadCentralDirectory() async {
    final dir = await StreamingZipReader._cacheDir();
    final srcModMs = await _getSourceModifiedMs();
    final cdFile = File(p.join(dir.path, '${_safeArchiveId}_cd.json'));

    bool cacheValid = false;
    try {
      final meta = await AppDatabase.instance.getArchiveMeta(item.cacheKey);
      if (meta != null &&
          srcModMs > 0 &&
          srcModMs <= meta.cachedAtMs &&
          srcModMs == meta.sourceModifiedMs) {
        if (!meta.isComic) {
          isValidComic = false;
          StreamingZipReader.knownNonComicKeys.add(item.cacheKey);
          entries = [];
          unawaited(ComicCoverIndexStore.instance.save(item, isComic: false));
          return;
        }
        if (await cdFile.exists()) {
          cacheValid = true;
        }
      }
    } catch (e) {
      // ignore: avoid_print
      print('[STREAMING_ZIP_WORKER_POOL] 捕获异常(L185): $e');
    }

    if (cacheValid) {
      try {
        final raw = await cdFile.readAsString();
        final list = jsonDecode(raw) as List<dynamic>;
        entries = list
            .map((e) => ZipImageEntry.fromJson(e as Map<String, dynamic>))
            .toList();
        isValidComic = entries.isNotEmpty;
        unawaited(ComicCoverIndexStore.instance.saveFromEntries(
          item,
          isValidComic: isValidComic,
          entries: entries,
        ));
        return;
      } catch (e) {
        // ignore: avoid_print
        print('[STREAMING_ZIP_WORKER_POOL] 捕获异常(L201): $e');
      }
    }

    // Source modified or no valid cache: wipe stale archive cache and rebuild.
    await _invalidateArchiveCache(dir);
    await _readCentralDirectory();

    try {
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      final validComic = isValidComic && entries.isNotEmpty;
      if (validComic) {
        await cdFile.writeAsString(
          jsonEncode(entries.map((e) => e.toJson()).toList()),
          flush: false,
        );
      }
      await AppDatabase.instance.upsertArchiveMeta(
        ArchiveMetaRecord(
          cacheKey: item.cacheKey,
          isComic: validComic,
          sourceModifiedMs: srcModMs,
          cachedAtMs: nowMs,
        ),
      );
      await ComicCoverIndexStore.instance.saveFromEntries(
        item,
        isValidComic: validComic,
        entries: entries,
      );
    } catch (e) {
      // ignore: avoid_print
      print('[STREAMING_ZIP_WORKER_POOL] 捕获异常(L230): $e');
    }
  }

  Future<void> _readCentralDirectory() async {
    final tailLen = min(65536 + 22, totalSize);
    final tailOffset = totalSize - tailLen;
    final tail = await _readRange(tailOffset, tailLen);

    int eocdPos = -1;
    for (int i = tail.length - 22; i >= 0; i--) {
      if (tail[i] == 0x50 &&
          tail[i + 1] == 0x4B &&
          tail[i + 2] == 0x05 &&
          tail[i + 3] == 0x06) {
        eocdPos = i;
        break;
      }
    }
    if (eocdPos < 0) {
      throw const FormatException('无效的 ZIP/CBZ 文件');
    }

    final bd = ByteData.sublistView(tail, eocdPos);
    final cdSize = bd.getUint32(12, Endian.little);
    final cdOffset = bd.getUint32(16, Endian.little);

    final Uint8List cdBytes;
    if (cdOffset >= tailOffset &&
        cdOffset + cdSize <= tailOffset + tail.length) {
      final rel = cdOffset - tailOffset;
      cdBytes = Uint8List.sublistView(tail, rel, rel + cdSize);
    } else {
      cdBytes = await _readRange(cdOffset, cdSize);
    }
    final parsed = <ZipImageEntry>[];
    int nonImageCount = 0;
    int pos = 0;
    while (pos + 46 <= cdBytes.length) {
      final sig = ByteData.sublistView(cdBytes, pos, pos + 46);
      if (sig.getUint32(0, Endian.little) != 0x02014b50) break;

      final method = sig.getUint16(10, Endian.little);
      final compSize = sig.getUint32(20, Endian.little);
      final uncompSize = sig.getUint32(24, Endian.little);
      final nameLen = sig.getUint16(28, Endian.little);
      final extraLen = sig.getUint16(30, Endian.little);
      final commentLen = sig.getUint16(32, Endian.little);
      final localOff = sig.getUint32(42, Endian.little);

      final nameStart = pos + 46;
      if (nameStart + nameLen > cdBytes.length) break;
      final name = utf8.decode(
        Uint8List.sublistView(cdBytes, nameStart, nameStart + nameLen),
        allowMalformed: true,
      );

      final lower = name.toLowerCase();
      final isDirOrMeta = name.endsWith('/') ||
          lower.contains('__macosx') ||
          lower.endsWith('/.ds_store') ||
          lower == '.ds_store' ||
          lower.endsWith('/thumbs.db') ||
          lower == 'thumbs.db';

      if (!isDirOrMeta) {
        final isImg = lower.endsWith('.jpg') ||
            lower.endsWith('.jpeg') ||
            lower.endsWith('.png') ||
            lower.endsWith('.webp') ||
            lower.endsWith('.avif') ||
            lower.endsWith('.heic') ||
            lower.endsWith('.heif') ||
            lower.endsWith('.jxl') ||
            lower.endsWith('.gif') ||
            lower.endsWith('.bmp') ||
            lower.endsWith('.tif') ||
            lower.endsWith('.tiff');

        if (isImg) {
          parsed.add(ZipImageEntry(
            name: name,
            compressionMethod: method,
            compressedSize: compSize,
            uncompressedSize: uncompSize,
            localHeaderOffset: localOff,
          ));
        } else {
          nonImageCount++;
          if (nonImageCount >= 2) {
            isValidComic = false;
            StreamingZipReader.knownNonComicKeys.add(item.cacheKey);
            entries = [];
            return;
          }
        }
      }
      pos += 46 + nameLen + extraLen + commentLen;
    }

    if (parsed.isEmpty) {
      isValidComic = false;
      StreamingZipReader.knownNonComicKeys.add(item.cacheKey);
      entries = [];
      return;
    }
    parsed.sort((a, b) => StreamingZipReader._naturalCompare(a.name, b.name));
    entries = parsed;
  }

  Future<void> _invalidateArchiveCache(Directory dir) async {
    unawaited(ComicCoverIndexStore.instance.invalidate(item.cacheKey));
    try {
      await for (final entity in dir.list()) {
        if (entity is File &&
            p.basename(entity.path).startsWith('${_safeArchiveId}_')) {
          await entity.delete();
        }
      }
    } catch (e) {
      // ignore: avoid_print
      print('[STREAMING_ZIP_WORKER_POOL] 捕获异常(L348): $e');
    }
  }

  Future<int> _getSourceModifiedMs() async {
    if (item.modified != null) {
      return item.modified!.millisecondsSinceEpoch;
    }
    try {
      if (item.sourceType == MediaSourceType.local) {
        final st = await File(item.path).stat();
        return st.modified.millisecondsSinceEpoch;
      }
    } catch (e) {
      // ignore: avoid_print
      print('[STREAMING_ZIP_WORKER_POOL] 捕获异常(L360): $e');
    }
    return 0;
  }
}
