import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import '../models/browser_item.dart';
import 'app_logger.dart';
import 'remote_server_repository.dart';

/// 音频文件内嵌标签（仅从音频文件头读取，不掺杂外部/在线歌词 metadata）。
class AudioTagInfo {
  final String? title;
  final String? artist;
  final String? album;
  final String? albumArtist;
  final int? trackNumber;
  final String? year;

  const AudioTagInfo({
    this.title,
    this.artist,
    this.album,
    this.albumArtist,
    this.trackNumber,
    this.year,
  });

  static const AudioTagInfo empty = AudioTagInfo();

  bool get isEmpty =>
      (title == null || title!.isEmpty) &&
      (artist == null || artist!.isEmpty) &&
      (album == null || album!.isEmpty) &&
      (albumArtist == null || albumArtist!.isEmpty) &&
      trackNumber == null &&
      (year == null || year!.isEmpty);

  bool get isNotEmpty => !isEmpty;
}

/// 轻量级纯音频内嵌标签读取服务（支持 MP3 ID3v2 / FLAC Vorbis / M4A MP4）。
///
/// 支持本地文件、SMB、WebDAV 范围读取，带内存 LRU 缓存和并发请求去重。
class AudioTagService {
  AudioTagService._();
  static final AudioTagService instance = AudioTagService._();

  static const int _maxTagReadBytes = 2 * 1024 * 1024;
  static const int _maxCacheEntries = 200;

  final LinkedHashMap<String, AudioTagInfo> _cache =
      LinkedHashMap<String, AudioTagInfo>();
  final Map<String, Future<AudioTagInfo?>> _inflight = {};

  /// 去除文件扩展名（保留 `.hidden` 类 dotfiles）。
  static String stripExtension(String name) {
    final trimmed = name.trim();
    final dot = trimmed.lastIndexOf('.');
    if (dot > 0 && dot < trimmed.length - 1) {
      return trimmed.substring(0, dot).trim();
    }
    return trimmed;
  }

  AudioTagInfo? getCached(BrowserItem item) {
    final key = item.physicalCacheKey;
    final hit = _cache.remove(key);
    if (hit != null) {
      _cache[key] = hit;
    }
    return hit;
  }

  Future<AudioTagInfo?> readFor(BrowserItem item) async {
    final key = item.physicalCacheKey;
    final cached = getCached(item);
    if (cached != null) {
      return cached.isEmpty ? null : cached;
    }
    final pending = _inflight[key];
    if (pending != null) return pending;

    final future = _readInternal(item, key);
    _inflight[key] = future;
    try {
      return await future;
    } finally {
      _inflight.remove(key);
    }
  }

  void _putCache(String key, AudioTagInfo info) {
    _cache.remove(key);
    _cache[key] = info;
    while (_cache.length > _maxCacheEntries) {
      _cache.remove(_cache.keys.first);
    }
  }

  Future<AudioTagInfo?> _readInternal(BrowserItem item, String key) async {
    RandomAccessFile? raf;
    try {
      int totalSize = item.size;
      if (item.sourceType == MediaSourceType.local) {
        final f = File(item.path);
        if (!await f.exists()) return null;
        raf = await f.open(mode: FileMode.read);
        totalSize = await raf.length();
      }
      if (totalSize <= 16) {
        _putCache(key, AudioTagInfo.empty);
        return null;
      }

      Future<Uint8List> readRange(int offset, int length) async {
        if (offset < 0 || offset >= totalSize || length <= 0) {
          return Uint8List(0);
        }
        final toRead = math.min(length, totalSize - offset);
        final localRaf = raf;
        if (localRaf != null) {
          await localRaf.setPosition(offset);
          return await localRaf.read(toRead);
        }
        return RemoteServerRepository.instance.readRemoteRange(
          item,
          offset: offset,
          length: toRead,
        );
      }

      final head = await readRange(0, 16384);
      if (head.length < 12) {
        _putCache(key, AudioTagInfo.empty);
        return null;
      }

      AudioTagInfo? info;
      // 1) MP3 / ID3v2
      if (head[0] == 0x49 && head[1] == 0x44 && head[2] == 0x33) {
        info = await _parseId3v2(head, readRange);
      }
      // 2) FLAC Vorbis Comment
      else if (head[0] == 0x66 &&
          head[1] == 0x4C &&
          head[2] == 0x61 &&
          head[3] == 0x43) {
        info = await _parseFlacVorbis(head, readRange);
      }
      // 3) MP4 / M4A / ALAC / AAC (ftyp)
      else if (head[4] == 0x66 &&
          head[5] == 0x74 &&
          head[6] == 0x79 &&
          head[7] == 0x70) {
        info = await _parseMp4Tags(totalSize, readRange);
      }

      final stored = (info == null || info.isEmpty) ? AudioTagInfo.empty : info;
      _putCache(key, stored);
      if (stored.isNotEmpty) {
        AppLogger.instance.log(
          'AUDIO_TAG',
          '已读取标签: ${item.name} -> title="${stored.title ?? ''}" '
          'artist="${stored.artist ?? ''}" album="${stored.album ?? ''}"',
        );
      }
      return stored.isEmpty ? null : stored;
    } catch (e) {
      AppLogger.instance.log('AUDIO_TAG', '读取音频标签失败(${item.name}): $e');
      return null;
    } finally {
      await raf?.close();
    }
  }

  Future<AudioTagInfo?> _parseId3v2(
    Uint8List head,
    Future<Uint8List> Function(int offset, int length) readRange,
  ) async {
    final version = head[3];
    if (version != 3 && version != 4) return null;
    final tagSize = _readSyncSafeInt(head, 6);
    final total = math.min(tagSize + 10, _maxTagReadBytes);
    final buf = total <= head.length ? head : await readRange(0, total);
    if (buf.length < 10) return null;

    int pos = 10;
    // 跳过 ID3v2 extended header（如存在）
    if ((head[5] & 0x40) != 0 && pos + 4 <= buf.length) {
      final extSize =
          version == 4 ? _readSyncSafeInt(buf, pos) : _readUint32BE(buf, pos);
      pos += extSize > 0 ? extSize : 0;
    }
    final limit = math.min(buf.length, tagSize + 10);

    String? title;
    String? artist;
    String? album;
    String? albumArtist;
    int? trackNumber;
    String? year;

    while (pos + 10 <= limit) {
      if (buf[pos] == 0) break;
      final frameId = ascii.decode(Uint8List.sublistView(buf, pos, pos + 4), allowInvalid: true);
      final frameSize = version == 4
          ? _readSyncSafeInt(buf, pos + 4)
          : _readUint32BE(buf, pos + 4);
      pos += 10;
      if (frameSize <= 0 || pos + frameSize > limit) break;
      final payload = Uint8List.sublistView(buf, pos, pos + frameSize);
      pos += frameSize;
      if (payload.length <= 1) continue;

      switch (frameId) {
        case 'TIT2':
          title ??= _cleanText(_decodeId3String(Uint8List.sublistView(payload, 1), payload[0]));
          break;
        case 'TPE1':
          artist ??= _cleanText(_decodeId3String(Uint8List.sublistView(payload, 1), payload[0]));
          break;
        case 'TALB':
          album ??= _cleanText(_decodeId3String(Uint8List.sublistView(payload, 1), payload[0]));
          break;
        case 'TPE2':
          albumArtist ??=
              _cleanText(_decodeId3String(Uint8List.sublistView(payload, 1), payload[0]));
          break;
        case 'TRCK':
          trackNumber ??=
              _parseTrackNumber(_decodeId3String(Uint8List.sublistView(payload, 1), payload[0]));
          break;
        case 'TDRC':
        case 'TYER':
          year ??= _cleanText(_decodeId3String(Uint8List.sublistView(payload, 1), payload[0]));
          break;
      }
      if (title != null &&
          artist != null &&
          album != null &&
          albumArtist != null &&
          trackNumber != null &&
          year != null) {
        break;
      }
    }
    return AudioTagInfo(
      title: title,
      artist: artist,
      album: album,
      albumArtist: albumArtist,
      trackNumber: trackNumber,
      year: year,
    );
  }

  Future<AudioTagInfo?> _parseFlacVorbis(
    Uint8List head,
    Future<Uint8List> Function(int offset, int length) readRange,
  ) async {
    int pos = 4;
    String? title;
    String? artist;
    String? album;
    String? albumArtist;
    int? trackNumber;
    String? year;

    while (pos + 4 <= head.length) {
      final header = head[pos];
      final isLast = (header & 0x80) != 0;
      final blockType = header & 0x7F;
      final blockLen =
          (head[pos + 1] << 16) | (head[pos + 2] << 8) | head[pos + 3];
      pos += 4;
      if (blockType == 4 && blockLen > 0 && blockLen <= _maxTagReadBytes) {
        final data = pos + blockLen <= head.length
            ? Uint8List.sublistView(head, pos, pos + blockLen)
            : await readRange(pos, blockLen);
        if (data.length >= 8) {
          int c = 0;
          final vendorLen = _readUint32LE(data, c);
          c += 4 + vendorLen;
          if (c + 4 <= data.length) {
            final count = _readUint32LE(data, c);
            c += 4;
            for (int i = 0; i < count && c + 4 <= data.length; i++) {
              final len = _readUint32LE(data, c);
              c += 4;
              if (len < 0 || c + len > data.length) break;
              final entry =
                  utf8.decode(Uint8List.sublistView(data, c, c + len), allowMalformed: true);
              c += len;
              final eq = entry.indexOf('=');
              if (eq <= 0) continue;
              final k = entry.substring(0, eq).toUpperCase();
              final v = entry.substring(eq + 1);
              switch (k) {
                case 'TITLE':
                  title ??= _cleanText(v);
                  break;
                case 'ARTIST':
                  artist ??= _cleanText(v);
                  break;
                case 'ALBUM':
                  album ??= _cleanText(v);
                  break;
                case 'ALBUMARTIST':
                case 'ALBUM ARTIST':
                  albumArtist ??= _cleanText(v);
                  break;
                case 'TRACKNUMBER':
                  trackNumber ??= _parseTrackNumber(v);
                  break;
                case 'DATE':
                case 'YEAR':
                  year ??= _cleanText(v);
                  break;
              }
            }
          }
        }
        break;
      }
      pos += blockLen;
      if (isLast || pos > _maxTagReadBytes) break;
    }

    return AudioTagInfo(
      title: title,
      artist: artist,
      album: album,
      albumArtist: albumArtist,
      trackNumber: trackNumber,
      year: year,
    );
  }

  /// 解析 MP4/M4A 顶层 box -> moov -> udta -> meta -> ilst。
  Future<AudioTagInfo?> _parseMp4Tags(
    int totalSize,
    Future<Uint8List> Function(int offset, int length) readRange,
  ) async {
    final moov = await _findMp4Box(readRange, 0, totalSize, 'moov');
    if (moov == null) return null;
    final udta = await _findMp4Box(
      readRange,
      moov.dataOffset,
      moov.endOffset,
      'udta',
    );
    if (udta == null) return null;
    final meta = await _findMp4Box(
      readRange,
      udta.dataOffset,
      udta.endOffset,
      'meta',
    );
    if (meta == null || meta.dataOffset + 4 >= meta.endOffset) return null;
    // meta 是 FullBox，dataOffset 前 4 字节为 version + flags
    final ilst = await _findMp4Box(
      readRange,
      meta.dataOffset + 4,
      meta.endOffset,
      'ilst',
    );
    if (ilst == null) return null;
    final ilstLen = ilst.endOffset - ilst.dataOffset;
    if (ilstLen <= 0 || ilstLen > _maxTagReadBytes) return null;

    final buf = await readRange(ilst.dataOffset, ilstLen);
    if (buf.length < 8) return null;

    String? title;
    String? artist;
    String? album;
    String? albumArtist;
    int? trackNumber;
    String? year;

    int pos = 0;
    while (pos + 8 <= buf.length) {
      final size = _readUint32BE(buf, pos);
      if (size < 8 || pos + size > buf.length) break;
      final type = latin1.decode(Uint8List.sublistView(buf, pos + 4, pos + 8));
      final itemEnd = pos + size;

      // 在 item box 内查找 data 子 box
      int sub = pos + 8;
      while (sub + 16 <= itemEnd) {
        final subSize = _readUint32BE(buf, sub);
        if (subSize < 16 || sub + subSize > itemEnd) break;
        final subType = latin1.decode(Uint8List.sublistView(buf, sub + 4, sub + 8));
        if (subType == 'data') {
          final valueBytes = Uint8List.sublistView(buf, sub + 16, sub + subSize);
          switch (type) {
            case '\u00A9nam':
              title ??= _cleanText(utf8.decode(valueBytes, allowMalformed: true));
              break;
            case '\u00A9ART':
              artist ??= _cleanText(utf8.decode(valueBytes, allowMalformed: true));
              break;
            case '\u00A9alb':
              album ??= _cleanText(utf8.decode(valueBytes, allowMalformed: true));
              break;
            case 'aART':
              albumArtist ??=
                  _cleanText(utf8.decode(valueBytes, allowMalformed: true));
              break;
            case '\u00A9day':
              year ??= _cleanText(utf8.decode(valueBytes, allowMalformed: true));
              break;
            case 'trkn':
              if (valueBytes.length >= 4) {
                final n = (valueBytes[2] << 8) | valueBytes[3];
                if (n > 0) trackNumber ??= n;
              }
              break;
          }
          break;
        }
        sub += subSize;
      }
      pos = itemEnd;
    }

    return AudioTagInfo(
      title: title,
      artist: artist,
      album: album,
      albumArtist: albumArtist,
      trackNumber: trackNumber,
      year: year,
    );
  }

  Future<({int dataOffset, int endOffset})?> _findMp4Box(
    Future<Uint8List> Function(int offset, int length) readRange,
    int start,
    int end,
    String targetType,
  ) async {
    int pos = start;
    int hops = 0;
    while (pos + 8 <= end && hops < 256) {
      hops++;
      final hdr = await readRange(pos, math.min(16, end - pos));
      if (hdr.length < 8) return null;
      int boxSize = _readUint32BE(hdr, 0);
      final type = latin1.decode(Uint8List.sublistView(hdr, 4, 8));
      int headerLen = 8;
      if (boxSize == 1) {
        if (hdr.length < 16) return null;
        boxSize = _readUint64BE(hdr, 8);
        headerLen = 16;
      } else if (boxSize == 0) {
        boxSize = end - pos;
      }
      if (boxSize < headerLen || pos + boxSize > end) return null;
      if (type == targetType) {
        return (dataOffset: pos + headerLen, endOffset: pos + boxSize);
      }
      pos += boxSize;
    }
    return null;
  }

  static String? _cleanText(String raw) {
    final s = raw.replaceAll('\x00', '').trim();
    return s.isEmpty ? null : s;
  }

  static int? _parseTrackNumber(String raw) {
    final cleaned = _cleanText(raw);
    if (cleaned == null) return null;
    final slash = cleaned.indexOf('/');
    final part = slash > 0 ? cleaned.substring(0, slash) : cleaned;
    final n = int.tryParse(part.trim());
    return (n != null && n > 0) ? n : null;
  }

  static String _decodeId3String(Uint8List bytes, int enc) {
    if (bytes.isEmpty) return '';
    if (enc == 0) return latin1.decode(bytes);
    if (enc == 3) return utf8.decode(bytes, allowMalformed: true);
    if (enc == 1) {
      if (bytes.length >= 2 && bytes[0] == 0xFE && bytes[1] == 0xFF) {
        return _decodeUtf16(Uint8List.sublistView(bytes, 2), littleEndian: false);
      }
      if (bytes.length >= 2 && bytes[0] == 0xFF && bytes[1] == 0xFE) {
        return _decodeUtf16(Uint8List.sublistView(bytes, 2), littleEndian: true);
      }
      return _decodeUtf16(bytes, littleEndian: true);
    }
    if (enc == 2) return _decodeUtf16(bytes, littleEndian: false);
    return utf8.decode(bytes, allowMalformed: true);
  }

  static String _decodeUtf16(Uint8List bytes, {required bool littleEndian}) {
    final len = bytes.length & ~1;
    final units = List<int>.generate(len ~/ 2, (i) {
      final b0 = bytes[i * 2];
      final b1 = bytes[i * 2 + 1];
      return littleEndian ? (b0 | (b1 << 8)) : ((b0 << 8) | b1);
    });
    return String.fromCharCodes(units);
  }

  static int _readSyncSafeInt(Uint8List b, int off) =>
      ((b[off] & 0x7F) << 21) |
      ((b[off + 1] & 0x7F) << 14) |
      ((b[off + 2] & 0x7F) << 7) |
      (b[off + 3] & 0x7F);

  static int _readUint32BE(Uint8List b, int off) =>
      (b[off] << 24) | (b[off + 1] << 16) | (b[off + 2] << 8) | b[off + 3];

  static int _readUint64BE(Uint8List b, int off) {
    final hi = _readUint32BE(b, off);
    final lo = _readUint32BE(b, off + 4);
    return (hi * 0x100000000) + lo;
  }

  static int _readUint32LE(Uint8List b, int off) =>
      b[off] | (b[off + 1] << 8) | (b[off + 2] << 16) | (b[off + 3] << 24);
}
