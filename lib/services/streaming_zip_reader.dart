import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import '../models/browser_item.dart';
import '../models/comic_settings.dart';
import '../utils/cache_key_utils.dart';
import 'app_database.dart';
import 'comic_cover_index_store.dart';
import 'comic_downscale_service.dart';
import 'remote_server_repository.dart';
import 'smb2_avio_service.dart';
import 'smb2_native_fs_service.dart';

class ZipImageEntry {
  final String name;
  final int compressionMethod;
  final int compressedSize;
  final int uncompressedSize;
  final int localHeaderOffset;

  const ZipImageEntry({
    required this.name,
    required this.compressionMethod,
    required this.compressedSize,
    required this.uncompressedSize,
    required this.localHeaderOffset,
  });

  Map<String, dynamic> toJson() => {
        'n': name,
        'm': compressionMethod,
        'c': compressedSize,
        'u': uncompressedSize,
        'o': localHeaderOffset,
      };

  factory ZipImageEntry.fromJson(Map<String, dynamic> j) => ZipImageEntry(
        name: j['n'] as String,
        compressionMethod: (j['m'] as num).toInt(),
        compressedSize: (j['c'] as num).toInt(),
        uncompressedSize: (j['u'] as num).toInt(),
        localHeaderOffset: (j['o'] as num).toInt(),
      );
}

/// Streaming random-access ZIP/CBZ reader with persistent disk LRU cache.
/// 漫画/图片分页读取抽象接口，供流式压缩包与普通图片目录共同复用。
abstract class ComicPageSource {
  String get sourceKey;
  int get pageCount;
  int get prefetchCount;
  set prefetchCount(int value);
  int get maxCacheBytes;
  set maxCacheBytes(int value);
  void applySettings(ComicSettings settings);
  Map<int, double> get pageRatios;
  Uint8List? getCachedPageSync(int index);
  Future<Uint8List?> getPage(int index, {bool prefetchNeighbors = true});
  Future<({Uint8List? bytes, String? error})> getPageResult(
    int index, {
    bool prefetchNeighbors = true,
    bool skipDownscaleReencode = false,
  });
  Future<void> close();
}

class StreamingZipReader implements ComicPageSource {
  @override
  String get sourceKey => item.cacheKey;

  @override
  int get pageCount => entries.length;
  final BrowserItem item;
  final int totalSize;
  RandomAccessFile? _raf;
  List<ZipImageEntry> entries = [];
  bool isValidComic = true;

  /// Native WebView transport can read and inflate these ZIP members directly
  /// from the SMB archive. Downscale/re-encode is left on the Dart path.
  bool get canUseNativePageTransport =>
      item.sourceType == MediaSourceType.smb &&
      item.smbServerId != null &&
      item.smbServerId!.isNotEmpty &&
      !_settings.autoDownscale &&
      entries.isNotEmpty &&
      entries.every((e) =>
          (e.compressionMethod == 0 || e.compressionMethod == 8) &&
          e.compressedSize <= 64 * 1024 * 1024 &&
          e.uncompressedSize <= 64 * 1024 * 1024);

  List<Map<String, dynamic>> get nativePageDescriptors => entries
      .map((e) => {
            'name': e.name,
            'compressionMethod': e.compressionMethod,
            'compressedSize': e.compressedSize,
            'uncompressedSize': e.uncompressedSize,
            'localHeaderOffset': e.localHeaderOffset,
          })
      .toList(growable: false);
  static final Set<String> knownNonComicKeys = {};

  final _memCache = LinkedHashMap<int, Uint8List>();
  int _memBytes = 0;
  final _inFlight = <int, Future<({Uint8List? bytes, String? error})>>{};
  final Map<int, double> pageRatios = {};
  static const int _maxMemPages = 40;
  static const int _maxMemBytes = 200 * 1024 * 1024;
  int _activePrefetchCenter = -1;
  Timer? _silentPrefetchTimer;
  bool _silentPrefetchRunning = false;

  int prefetchCount = 1;
  int maxCacheBytes = 1024 * 1024 * 1024;
  ComicSettings _settings = const ComicSettings();

  @override
  void applySettings(ComicSettings settings) {
    final changed = _settings.autoDownscale != settings.autoDownscale ||
        _settings.downscaleShortEdge != settings.downscaleShortEdge ||
        _settings.downscaleAlgorithm != settings.downscaleAlgorithm ||
        _settings.downscaleFormat != settings.downscaleFormat ||
        _settings.downscaleQuality != settings.downscaleQuality ||
        _settings.downscaleNativeEngine != settings.downscaleNativeEngine ||
        _settings.downscaleZeroReencodeNative != settings.downscaleZeroReencodeNative ||
        _settings.expZipInflateAccel != settings.expZipInflateAccel ||
        _settings.expZipInflateMode != settings.expZipInflateMode;
    _settings = settings;
    prefetchCount = settings.prefetchPages;
    maxCacheBytes = settings.cacheSizeMb * 1024 * 1024;
    if (changed) {
      _memCache.clear();
      _memBytes = 0;
      pageRatios.clear();
    }
  }
  late final String _safeArchiveId;

  StreamingZipReader._(this.item, this.totalSize) {
    _safeArchiveId = CacheKeyUtils.safeFileStem(item.cacheKey);
  }


  static Future<Directory> _cacheDir() async {
    final tmp = await getTemporaryDirectory();
    final dir = Directory(p.join(tmp.path, 'comic_pages'));
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    return dir;
  }

  static Future<int> getDiskCacheBytes() async {
    try {
      final dir = await _cacheDir();
      int sum = 0;
      await for (final entity in dir.list()) {
        if (entity is File) sum += await entity.length();
      }
      return sum;
    } catch (_) {
      return 0;
    }
  }

  static Future<void> clearDiskCache() async {
    try {
      final dir = await _cacheDir();
      if (await dir.exists()) {
        await dir.delete(recursive: true);
      }
    } catch (_) {}
  }

  static Future<StreamingZipReader> open(BrowserItem item) async {
    int size = item.size;
    RandomAccessFile? raf;
    if (item.sourceType == MediaSourceType.local) {
      final f = File(item.path);
      raf = await f.open(mode: FileMode.read);
      size = await raf.length();
    }
    final reader = StreamingZipReader._(item, size).._raf = raf;
    await reader._loadOrReadCentralDirectory();
    return reader;
  }

  Uint8List? getCachedPageSync(int index) => _memCache[index];

  Future<Uint8List> _readRange(int offset, int length) async {
    if (offset >= totalSize || length <= 0) return Uint8List(0);
    final toRead = min(length, totalSize - offset);
    if (item.sourceType == MediaSourceType.local) {
      await _raf!.setPosition(offset);
      return await _raf!.read(toRead);
    }
    if (item.sourceType == MediaSourceType.smb &&
        item.smbServerId != null) {
      final nativeBytes = await Smb2NativeFsService.instance.readRange(
        serverId: item.smbServerId!,
        smbPath: item.path,
        offset: offset,
        length: toRead,
      );
      if (nativeBytes != null && nativeBytes.isNotEmpty) return nativeBytes;
      throw StateError('Native libsmb2 ZIP range read failed: ${item.path} @ $offset');
    }
    return RemoteServerRepository.instance.readRemoteRange(
      item,
      offset: offset,
      length: toRead,
    );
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
    } catch (_) {}
    return 0;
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
    } catch (_) {}
  }

  static Future<void> preloadNonComicFlags(List<BrowserItem> items) async {
    final comics = items.where((e) => e.isComic).toList();
    if (comics.isEmpty) return;
    try {
      final metaMap = await AppDatabase.instance.getArchiveMetaBatch(
        comics.map((e) => e.cacheKey).toList(),
      );
      for (final item in comics) {
        final meta = metaMap[item.cacheKey];
        if (meta == null) continue;
        final itemModMs = item.modified?.millisecondsSinceEpoch ?? -1;
        final matches = meta.sourceModifiedMs <= 0 ||
            itemModMs <= 0 ||
            meta.sourceModifiedMs == itemModMs;
        if (!meta.isComic && matches) {
          knownNonComicKeys.add(item.cacheKey);
        } else if (meta.isComic && matches) {
          knownNonComicKeys.remove(item.cacheKey);
        }
      }
    } catch (_) {}
  }

  Future<void> _loadOrReadCentralDirectory() async {
    final dir = await _cacheDir();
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
          knownNonComicKeys.add(item.cacheKey);
          entries = [];
          unawaited(ComicCoverIndexStore.instance.save(item, isComic: false));
          return;
        }
        if (await cdFile.exists()) {
          cacheValid = true;
        }
      }
    } catch (_) {}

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
      } catch (_) {}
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
    } catch (_) {}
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
            knownNonComicKeys.add(item.cacheKey);
            entries = [];
            return;
          }
        }
      }
      pos += 46 + nameLen + extraLen + commentLen;
    }

    if (parsed.isEmpty) {
      isValidComic = false;
      knownNonComicKeys.add(item.cacheKey);
      entries = [];
      return;
    }
    parsed.sort((a, b) => _naturalCompare(a.name, b.name));
    entries = parsed;
  }

  static final _InflateWorkerPool _inflatePool = _InflateWorkerPool(2);

  static Future<Uint8List> _inflateRawInIsolate(
    Uint8List compData, {
    bool useDartIoZlib = false,
  }) {
    return _inflatePool.inflate(compData, useDartIoZlib: useDartIoZlib);
  }

  static int _naturalCompare(String a, String b) {
    int ia = 0, ib = 0;
    final la = a.length, lb = b.length;
    while (ia < la && ib < lb) {
      final ca = a.codeUnitAt(ia);
      final cb = b.codeUnitAt(ib);
      final da = ca >= 48 && ca <= 57;
      final db = cb >= 48 && cb <= 57;
      if (da && db) {
        int sa = ia, sb = ib;
        while (ia < la && a.codeUnitAt(ia) >= 48 && a.codeUnitAt(ia) <= 57) {
          ia++;
        }
        while (ib < lb && b.codeUnitAt(ib) >= 48 && b.codeUnitAt(ib) <= 57) {
          ib++;
        }
        while (sa < ia && a.codeUnitAt(sa) == 48) {
          sa++;
        }
        while (sb < ib && b.codeUnitAt(sb) == 48) {
          sb++;
        }
        final lenA = ia - sa;
        final lenB = ib - sb;
        if (lenA != lenB) return lenA.compareTo(lenB);
        for (int k = 0; k < lenA; k++) {
          final diff = a.codeUnitAt(sa + k) - b.codeUnitAt(sb + k);
          if (diff != 0) return diff;
        }
        final zeroDiff = (ia - sa) - (ib - sb);
        if (zeroDiff != 0) return zeroDiff;
      } else {
        final laChar = (ca >= 65 && ca <= 90) ? ca + 32 : ca;
        final lbChar = (cb >= 65 && cb <= 90) ? cb + 32 : cb;
        if (laChar != lbChar) return laChar.compareTo(lbChar);
        ia++;
        ib++;
      }
    }
    return (la - ia).compareTo(lb - ib);
  }

  void _putMem(int index, Uint8List data) {
    final prev = _memCache.remove(index);
    if (prev != null) _memBytes -= prev.length;
    while ((_memCache.length >= _maxMemPages ||
            _memBytes + data.length > _maxMemBytes) &&
        _memCache.isNotEmpty) {
      final evicted = _memCache.remove(_memCache.keys.first);
      if (evicted != null) _memBytes -= evicted.length;
    }
    _memCache[index] = data;
    _memBytes += data.length;
    if (!pageRatios.containsKey(index)) {
      final r = _parseImageAspectRatio(data);
      if (r != null && r > 0.05 && r < 20.0) {
        pageRatios[index] = r;
      }
    }
  }

  static double? _parseImageAspectRatio(Uint8List b) {
    if (b.length < 24) return null;
    // PNG: 89 50 4E 47 ... IHDR width@16, height@20
    if (b[0] == 0x89 && b[1] == 0x50 && b[2] == 0x4E && b[3] == 0x47) {
      final bd = ByteData.sublistView(b, 16, 24);
      final w = bd.getUint32(0);
      final h = bd.getUint32(4);
      if (w > 0 && h > 0) return w / h;
    }
    // GIF: 47 49 46 38 ... width@6, height@8 (LE)
    if (b[0] == 0x47 && b[1] == 0x49 && b[2] == 0x46) {
      final bd = ByteData.sublistView(b, 6, 10);
      final w = bd.getUint16(0, Endian.little);
      final h = bd.getUint16(2, Endian.little);
      if (w > 0 && h > 0) return w / h;
    }
    // JPEG: FF D8 ... scan SOF0..SOF3 (FF C0..C3)
    if (b[0] == 0xFF && b[1] == 0xD8) {
      int i = 2;
      while (i + 9 < b.length) {
        if (b[i] != 0xFF) break;
        final marker = b[i + 1];
        if (marker == 0xD9 || marker == 0xDA) break;
        if (marker >= 0xC0 && marker <= 0xC3) {
          final h = (b[i + 5] << 8) | b[i + 6];
          final w = (b[i + 7] << 8) | b[i + 8];
          if (w > 0 && h > 0) return w / h;
          break;
        }
        if (i + 3 >= b.length) break;
        final segLen = (b[i + 2] << 8) | b[i + 3];
        if (segLen < 2) break;
        i += 2 + segLen;
      }
    }
    return null;
  }

  Future<File> _pageFile(int index, {bool rawMode = false}) async {
    final dir = await _cacheDir();
    final dsTag = (_settings.autoDownscale && !rawMode)
        ? '_ds${_settings.downscaleShortEdge}_${_settings.downscaleAlgorithm.name}_${_settings.downscaleFormat.name}_q${_settings.downscaleQuality}'
        : '';
    return File(p.join(dir.path, '${_safeArchiveId}_p$index$dsTag.img'));
  }

  static int _writesSinceLimitCheck = 0;
  static int _lastLimitCheckMs = 0;
  static bool _enforcingDiskLimit = false;

  Future<void> _enforceDiskLimit() async {
    _writesSinceLimitCheck++;
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    if (_enforcingDiskLimit ||
        (_writesSinceLimitCheck < 20 && nowMs - _lastLimitCheckMs < 30000)) {
      return;
    }
    _enforcingDiskLimit = true;
    _writesSinceLimitCheck = 0;
    _lastLimitCheckMs = nowMs;
    try {
      final dir = await _cacheDir();
      final files = <({File file, int size, DateTime mtime})>[];
      int total = 0;
      await for (final entity in dir.list()) {
        if (entity is File) {
          final st = await entity.stat();
          total += st.size;
          files.add((file: entity, size: st.size, mtime: st.modified));
        }
      }
      if (total <= maxCacheBytes) return;
      files.sort((a, b) => a.mtime.compareTo(b.mtime));
      for (final f in files) {
        if (total <= maxCacheBytes) break;
        try {
          await f.file.delete();
          total -= f.size;
        } catch (_) {}
      }
    } catch (_) {
    } finally {
      _enforcingDiskLimit = false;
    }
  }

  @override
  Future<Uint8List?> getPage(int index, {bool prefetchNeighbors = true}) async {
    final res = await getPageResult(index, prefetchNeighbors: prefetchNeighbors);
    return res.bytes;
  }

  @override
  Future<({Uint8List? bytes, String? error})> getPageResult(
    int index, {
    bool prefetchNeighbors = true,
    bool skipDownscaleReencode = false,
  }) {
    if (index < 0 || index >= entries.length) {
      return Future.value((bytes: null, error: '页码越界 (${index + 1}/${entries.length})'));
    }
    final mem = _memCache.remove(index);
    if (mem != null) {
      _memCache[index] = mem;
      if (prefetchNeighbors) _prefetchAround(index);
      return Future.value((bytes: mem, error: null));
    }

    return _inFlight.putIfAbsent(index, () async {
      try {
        // 1. Check persistent disk cache first
        final diskFile = await _pageFile(index, rawMode: skipDownscaleReencode);
        if (await diskFile.exists()) {
          final bytes = await diskFile.readAsBytes();
          if (bytes.isNotEmpty) {
            _putMem(index, bytes);
            unawaited(diskFile.setLastModified(DateTime.now()).catchError((_) => diskFile));
            if (prefetchNeighbors) _prefetchAround(index);
            return (bytes: bytes, error: null);
          }
        }

        // 2. Prefer native libsmb2 ZIP-member read/inflate for SMB archives.
        // The WebView path can stream the resulting image directly from the
        // native proxy; Flutter widgets receive only the decoded image bytes.
        final entry = entries[index];
        Uint8List? nativeDecoded;
        if (item.sourceType == MediaSourceType.smb &&
            item.smbServerId != null &&
            Smb2AvioService.instance.isSupportedPlatform) {
          nativeDecoded = await Smb2NativeFsService.instance.readZipEntry(
            serverId: item.smbServerId!,
            smbPath: item.path,
            localHeaderOffset: entry.localHeaderOffset,
            compressedSize: entry.compressedSize,
            uncompressedSize: entry.uncompressedSize,
            compressionMethod: entry.compressionMethod,
          );
        }

        Uint8List decoded;
        if (nativeDecoded != null && nativeDecoded.isNotEmpty) {
          decoded = nativeDecoded;
        } else {
          // Compatibility path for non-SMB sources, oversized/encrypted ZIP
          // members, unsupported compression methods, or native read failures.
          final estNameLen = utf8.encode(entry.name).length;
          const extraGuess = 64;
          final mergedLen = 30 + estNameLen + extraGuess + entry.compressedSize;
          final merged = await _readRange(entry.localHeaderOffset, mergedLen);
          if (merged.length < 30) {
            return (bytes: null, error: 'ZIP 本地文件头读取不完整 (${merged.length}/30 B)');
          }
          final bd = ByteData.sublistView(merged, 0, 30);
          final nameLen = bd.getUint16(26, Endian.little);
          final extraLen = bd.getUint16(28, Endian.little);
          final relDataStart = 30 + nameLen + extraLen;
          final relDataEnd = relDataStart + entry.compressedSize;

          final Uint8List compData;
          if (relDataEnd <= merged.length) {
            compData = Uint8List.sublistView(merged, relDataStart, relDataEnd);
          } else {
            final dataOffset = entry.localHeaderOffset + relDataStart;
            compData = await _readRange(dataOffset, entry.compressedSize);
          }
          if (compData.isEmpty && entry.compressedSize > 0) {
            return (bytes: null, error: '远程读取返回空数据 (${entry.name})');
          }
          if (entry.compressionMethod == 0) {
            decoded = compData;
          } else if (entry.compressionMethod == 8) {
            Uint8List? fastBytes;
            final useExp = _settings.expZipInflateAccel;
            if (useExp &&
                _settings.expZipInflateMode == ExpZipInflateMode.androidInflater &&
                Platform.isAndroid) {
              fastBytes = await ComicDownscaleService.instance.inflateRawAndroid(
                compData,
                entry.uncompressedSize,
              );
            }
            if (fastBytes != null && fastBytes.isNotEmpty) {
              decoded = fastBytes;
            } else {
              final useDartIo = useExp &&
                  _settings.expZipInflateMode == ExpZipInflateMode.dartIoZlib;
              if (compData.length > 64 * 1024) {
                decoded = await _inflateRawInIsolate(compData, useDartIoZlib: useDartIo);
              } else if (useDartIo) {
                try {
                  final raw = ZLibCodec(raw: true).decoder.convert(compData);
                  decoded = raw is Uint8List ? raw : Uint8List.fromList(raw);
                } catch (_) {
                  final raw = ZLibDecoder(raw: true).convert(compData);
                  decoded = raw is Uint8List ? raw : Uint8List.fromList(raw);
                }
              } else {
                final raw = ZLibDecoder(raw: true).convert(compData);
                decoded = raw is Uint8List ? raw : Uint8List.fromList(raw);
              }
            }
          } else {
            return (bytes: null, error: '不支持的 ZIP 压缩方式: ${entry.compressionMethod}');
          }
        }

        if (decoded.isEmpty) {
          return (bytes: null, error: '解压后图片数据为空 (${entry.name})');
        }
        if (!skipDownscaleReencode) {
          decoded = await ComicDownscaleService.instance.processIfNeeded(
            decoded,
            enabled: _settings.autoDownscale,
            targetShortEdge: _settings.downscaleShortEdge,
            algorithm: _settings.downscaleAlgorithm,
            concurrency: _settings.downscaleConcurrency,
            format: _settings.downscaleFormat,
            quality: _settings.downscaleQuality,
            useNativeEngine: _settings.downscaleNativeEngine,
          );
        }
        _putMem(index, decoded);
        unawaited(() async {
          try {
            await diskFile.writeAsBytes(decoded, flush: false);
            await _enforceDiskLimit();
          } catch (_) {}
        }());

        if (prefetchNeighbors) _prefetchAround(index);
        return (bytes: decoded, error: null);
      } catch (e) {
        return (bytes: null, error: '加载失败: $e');
      } finally {
        _inFlight.remove(index);
      }
    });
  }

  void _prefetchAround(int index) {
    _activePrefetchCenter = index;
    // Tier 1 (高优先级): 立即预取相邻 ±1 页
    for (final adj in [index + 1, index - 1]) {
      if (adj >= 0 &&
          adj < entries.length &&
          !_memCache.containsKey(adj) &&
          !_inFlight.containsKey(adj)) {
        unawaited(getPage(adj, prefetchNeighbors: false).catchError((_) => null));
      }
    }
    // Tier 2 (后台静默低优先级): 停留 120ms 后串行预取后续 3-5 页，翻页即自动让路
    _silentPrefetchTimer?.cancel();
    _silentPrefetchTimer = Timer(const Duration(milliseconds: 120), () {
      unawaited(_runSilentPrefetch(index));
    });
  }

  Future<void> _runSilentPrefetch(int center) async {
    if (_silentPrefetchRunning || center != _activePrefetchCenter) return;
    _silentPrefetchRunning = true;
    try {
      final ahead = max(prefetchCount, 4).clamp(1, 6);
      for (int i = 2; i <= ahead; i++) {
        if (center != _activePrefetchCenter || _raf == null && item.sourceType == MediaSourceType.local) {
          break;
        }
        final target = center + i;
        if (target < 0 || target >= entries.length) break;
        if (_memCache.containsKey(target) || _inFlight.containsKey(target)) {
          continue;
        }
        await getPage(target, prefetchNeighbors: false).catchError((_) => null);
      }
    } finally {
      _silentPrefetchRunning = false;
    }
  }

  Future<void> close() async {
    _activePrefetchCenter = -1;
    _silentPrefetchTimer?.cancel();
    _silentPrefetchTimer = null;
    _memCache.clear();
    _memBytes = 0;
    _inFlight.clear();
    await _raf?.close();
    _raf = null;
  }
}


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
