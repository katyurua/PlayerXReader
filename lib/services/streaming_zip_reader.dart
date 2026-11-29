import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';
import 'streaming_zip_reader.dart';
import '../models/browser_item.dart';
import 'app_logger.dart';
import 'smb_service.dart';
import 'thumbnail_service.dart';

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
}

/// Streaming random-access ZIP/CBZ reader: reads ONLY the End-of-Central-Directory
/// and Central Directory, then fetches & decompresses individual pages on demand.
class StreamingZipReader {
  final BrowserItem item;
  final int totalSize;
  RandomAccessFile? _raf;
  List<ZipImageEntry> entries = [];

  final _pageCache = LinkedHashMap<int, Uint8List>();
  final _inFlight = <int, Future<Uint8List?>>{};
  int prefetchCount = 1;
  int maxCacheBytes = 1024 * 1024 * 1024;
  int _currentCacheBytes = 0;
  static int totalGlobalCacheBytes = 0;

  StreamingZipReader._(this.item, this.totalSize);

  static Future<StreamingZipReader> open(BrowserItem item) async {
    int size = item.size;
    RandomAccessFile? raf;
    if (item.sourceType == MediaSourceType.local) {
      final f = File(item.path);
      raf = await f.open(mode: FileMode.read);
      size = await raf.length();
    }
    final reader = StreamingZipReader._(item, size).._raf = raf;
    await reader._readCentralDirectory();
    return reader;
  }

  Future<Uint8List> _readRange(int offset, int length) async {
    if (offset >= totalSize || length <= 0) return Uint8List(0);
    final toRead = min(length, totalSize - offset);
    if (item.sourceType == MediaSourceType.local) {
      await _raf!.setPosition(offset);
      return await _raf!.read(toRead);
    } else {
      final pool = SmbService.instance.getCachedPool(item.smbServerId!);
      if (pool == null) throw StateError('SMB not connected');
      return await pool.readFileRange(item.path, offset: offset, length: toRead);
    }
  }

  Future<void> _readCentralDirectory() async {
    final tailLen = min(65536 + 22, totalSize);
    final tailOffset = totalSize - tailLen;
    final tail = await _readRange(tailOffset, tailLen);

    // Search backwards for EOCD signature 0x06054b50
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

    final cdBytes = await _readRange(cdOffset, cdSize);
    final parsed = <ZipImageEntry>[];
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
      final isImg = !name.endsWith('/') &&
          !lower.contains('__macosx') &&
          (lower.endsWith('.jpg') ||
              lower.endsWith('.jpeg') ||
              lower.endsWith('.png') ||
              lower.endsWith('.webp') ||
              lower.endsWith('.gif') ||
              lower.endsWith('.bmp'));

      if (isImg) {
        parsed.add(ZipImageEntry(
          name: name,
          compressionMethod: method,
          compressedSize: compSize,
          uncompressedSize: uncompSize,
          localHeaderOffset: localOff,
        ));
      }
      pos += 46 + nameLen + extraLen + commentLen;
    }

    parsed.sort((a, b) => _naturalCompare(a.name, b.name));
    entries = parsed;
  }

  static int _naturalCompare(String a, String b) {
    final reg = RegExp(r'(\d+|\D+)');
    final ma = reg.allMatches(a.toLowerCase()).map((m) => m.group(0)!).toList();
    final mb = reg.allMatches(b.toLowerCase()).map((m) => m.group(0)!).toList();
    final len = min(ma.length, mb.length);
    for (int i = 0; i < len; i++) {
      final na = int.tryParse(ma[i]);
      final nb = int.tryParse(mb[i]);
      if (na != null && nb != null) {
        final cmp = na.compareTo(nb);
        if (cmp != 0) return cmp;
      } else {
        final cmp = ma[i].compareTo(mb[i]);
        if (cmp != 0) return cmp;
      }
    }
    return ma.length.compareTo(mb.length);
  }

  Future<Uint8List?> getPage(int index, {bool prefetchNeighbors = true}) {
    if (index < 0 || index >= entries.length) return Future.value(null);
    final cached = _pageCache.remove(index);
    if (cached != null) {
      _pageCache[index] = cached;
      if (prefetchNeighbors) _prefetchAround(index);
      return Future.value(cached);
    }

    return _inFlight.putIfAbsent(index, () async {
      try {
        final entry = entries[index];
        final lh = await _readRange(entry.localHeaderOffset, 30);
        if (lh.length < 30) return null;
        final bd = ByteData.sublistView(lh);
        final nameLen = bd.getUint16(26, Endian.little);
        final extraLen = bd.getUint16(28, Endian.little);
        final dataOffset = entry.localHeaderOffset + 30 + nameLen + extraLen;

        final compData = await _readRange(dataOffset, entry.compressedSize);
        Uint8List decoded;
        if (entry.compressionMethod == 0) {
          decoded = compData;
        } else if (entry.compressionMethod == 8) {
          final raw = ZLibDecoder(raw: true).convert(compData);
          decoded = raw is Uint8List ? raw : Uint8List.fromList(raw);
        } else {
          throw UnsupportedError('不支持的 ZIP 压缩方式: ${entry.compressionMethod}');
        }

        while (_currentCacheBytes + decoded.length > maxCacheBytes &&
            _pageCache.isNotEmpty) {
          final firstKey = _pageCache.keys.first;
          final removed = _pageCache.remove(firstKey);
          if (removed != null) {
            _currentCacheBytes -= removed.length;
            totalGlobalCacheBytes = (totalGlobalCacheBytes - removed.length).clamp(0, 1 << 62);
          }
        }
        _pageCache[index] = decoded;
        _currentCacheBytes += decoded.length;
        totalGlobalCacheBytes += decoded.length;
        if (prefetchNeighbors) _prefetchAround(index);
        return decoded;
      } catch (_) {
        return null;
      } finally {
        _inFlight.remove(index);
      }
    });
  }

  void _prefetchAround(int index) {
    for (int i = 1; i <= prefetchCount; i++) {
      final next = index + i;
      if (next >= 0 &&
          next < entries.length &&
          !_pageCache.containsKey(next) &&
          !_inFlight.containsKey(next)) {
        getPage(next, prefetchNeighbors: false);
      }
    }
  }

  Future<void> close() async {
    totalGlobalCacheBytes = (totalGlobalCacheBytes - _currentCacheBytes).clamp(0, 1 << 62);
    _currentCacheBytes = 0;
    _pageCache.clear();
    _inFlight.clear();
    await _raf?.close();
    _raf = null;
  }
}
