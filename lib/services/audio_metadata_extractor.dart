import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import '../models/browser_item.dart';
import 'remote_server_repository.dart';

/// 轻量级音频标签与搜索线索模型。
class AudioTagMetadata {
  final String? title;
  final String? artist;
  final String? album;
  final String? albumArtist;
  final int? durationMs;

  const AudioTagMetadata({
    this.title,
    this.artist,
    this.album,
    this.albumArtist,
    this.durationMs,
  });

  bool get hasPrimaryTag =>
      (title != null && title!.trim().isNotEmpty) ||
      (artist != null && artist!.trim().isNotEmpty) ||
      (album != null && album!.trim().isNotEmpty);

  @override
  String toString() =>
      'AudioTagMetadata(title=$title, artist=$artist, album=$album, albumArtist=$albumArtist, durationMs=$durationMs)';
}

/// 综合文件内 tag、文件名与父级文件夹推导出的歌词搜索线索。
class LyricSearchHint {
  final String title;
  final String? artist;
  final String? album;
  final int? durationMs;
  final bool fromTag;
  final bool fromCue;

  const LyricSearchHint({
    required this.title,
    this.artist,
    this.album,
    this.durationMs,
    this.fromTag = false,
    this.fromCue = false,
  });

  /// 生成用于网易云模糊搜索的候选关键词（去重，按精准度从高到低）。
  List<String> buildSearchQueries() {
    final queries = <String>[];
    final seen = <String>{};

    void add(String raw) {
      final q = raw.replaceAll(RegExp(r'\s+'), ' ').trim();
      if (q.isEmpty) return;
      final key = q.toLowerCase();
      if (seen.add(key)) {
        queries.add(q);
      }
    }

    final t = title.trim();
    final ar = artist?.trim() ?? '';
    final al = album?.trim() ?? '';

    if (t.isNotEmpty && ar.isNotEmpty) {
      add('$t $ar');
    }
    if (t.isNotEmpty && al.isNotEmpty) {
      add('$t $al');
    }
    if (t.isNotEmpty) {
      add(t);
    }
    return queries;
  }

  /// 默认填入手动搜索框的关键词。
  String get primaryQuery {
    final qs = buildSearchQueries();
    return qs.isNotEmpty ? qs.first : title;
  }
}

/// 纯 Dart 轻量级音频元数据提取器（按需 Range 读取，兼容本地与 SMB/WebDAV）：
/// - MP3: ID3v2.2/2.3/2.4 (TIT2/TT2, TPE1/TP1, TALB/TAL, TPE2/TP2) + ID3v1 尾部兜底
/// - FLAC: VORBIS_COMMENT (TITLE, ARTIST, ALBUM, ALBUMARTIST) + STREAMINFO 时长
/// - M4A/MP4/ALAC: moov/udta/meta/ilst (©nam, ©ART, ©alb, aART)
class AudioMetadataExtractor {
  AudioMetadataExtractor._();

  static const int _maxTagReadBytes = 512 * 1024;

  static final RegExp _reLeadingTrack = RegExp(
    r'^\s*(?:\[\d{1,3}\]|\(\d{1,3}\)|\d{1,3}\s*[-._、\s]+)',
  );
  static final RegExp _reBracketNoise = RegExp(
    r'[\[\(（【][^\]\)）】]*?(?:flac|mp3|wav|aac|alac|ape|dsd|ogg|m4a|lossless|hi-?res|24bit|16bit|\d{2,3}\s*khz|\d{3}\s*kbps|cd|web|remaster(?:ed)?|mastered|deluxe|limited|bonus|ost)[^\]\)）】]*?[\]\)）】]',
    caseSensitive: false,
  );
  static final RegExp _reGenericFolder = RegExp(
    r'^(?:music|audio|songs?|tracks?|downloads?|media|mp3|flac|wav|alac|opus|ogg|lossless|hi-?res|albums?|singles?|disc\s*\d+|cd\s*\d+|d\d+|vol\.?\s*\d+|无损|音乐|歌曲|下载|华语|欧美|日韩|纯音乐|本地音乐|shared?|storage|emulated|cached_music|app_flutter|files|data|user|com\.katyurua\.playerxreader|\d+)$',
    caseSensitive: false,
  );

  static Future<AudioTagMetadata> extract(BrowserItem item) async {
    if (!item.isAudio) return const AudioTagMetadata();
    RandomAccessFile? raf;
    try {
      int totalSize = item.size;
      if (item.sourceType == MediaSourceType.local) {
        final f = File(item.path);
        if (!await f.exists()) return const AudioTagMetadata();
        raf = await f.open(mode: FileMode.read);
        totalSize = await raf.length();
      }
      if (totalSize <= 16) return const AudioTagMetadata();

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
      if (head.length < 12) return const AudioTagMetadata();

      // 1. MP3 ID3v2
      if (head[0] == 0x49 && head[1] == 0x44 && head[2] == 0x33) {
        final v2 = await _parseId3v2(head, readRange);
        if (v2.hasPrimaryTag) return v2;
      }

      // 2. FLAC
      if (head[0] == 0x66 &&
          head[1] == 0x4C &&
          head[2] == 0x61 &&
          head[3] == 0x43) {
        return await _parseFlac(head, totalSize, readRange);
      }

      // 3. M4A / MP4 / ALAC
      if (head.length >= 8 &&
          head[4] == 0x66 &&
          head[5] == 0x74 &&
          head[6] == 0x79 &&
          head[7] == 0x70) {
        return await _parseMp4(head, totalSize, readRange);
      }

      // 3.5. Ogg Opus / Vorbis (OggS)
      if (head.length >= 28 &&
          head[0] == 0x4F &&
          head[1] == 0x67 &&
          head[2] == 0x67 &&
          head[3] == 0x53) {
        final ogg = await _parseOgg(head, totalSize, readRange);
        if (ogg.hasPrimaryTag) return ogg;
      }

      // 4. MP3 ID3v1 尾部兜底
      final ext = p.extension(item.name).toLowerCase();
      if (ext == '.mp3' && totalSize >= 128) {
        final tail = await readRange(totalSize - 128, 128);
        return _parseId3v1(tail);
      }

      return const AudioTagMetadata();
    } catch (_) {
      return const AudioTagMetadata();
    } finally {
      await raf?.close().catchError((_) {});
    }
  }

  /// 将 CUE 曲目信息、文件内 Tag、文件名和文件夹名融合为最高优先级的搜索线索。
  static LyricSearchHint resolveSearchHint(
    BrowserItem item, {
    AudioTagMetadata? tag,
    int? playerDurationMs,
  }) {
    if (item.isCueTrack) {
      final cueTitle = _cleanText(item.cueTitle);
      final cueArtist = _cleanText(item.cuePerformer);
      final cueAlbum = _cleanText(item.cueAlbum);
      final cueDurationMs = (item.cueStartMs != null &&
              item.cueEndMs != null &&
              item.cueEndMs! > item.cueStartMs!)
          ? (item.cueEndMs! - item.cueStartMs!)
          : null;
      final durationMs = (playerDurationMs != null && playerDurationMs > 0)
          ? playerDurationMs
          : cueDurationMs;
      final hasCueMeta = cueTitle != null || cueArtist != null || cueAlbum != null;

      String? title = cueTitle ?? _cleanText(tag?.title);
      String? artist =
          cueArtist ?? _cleanText(tag?.artist) ?? _cleanText(tag?.albumArtist);
      String? album = cueAlbum ?? _cleanText(tag?.album);

      // 文件名/文件夹仅在 CUE 与 tag 均缺失时兜底，避免整轨 WAV 名干扰单曲搜索
      if (title == null || title.isEmpty) {
        final parsedFile = parseFileName(item.name);
        title = parsedFile.title;
        artist ??= parsedFile.artist;
      }
      final folderHints = _extractFolderHints(item.path);
      album ??= folderHints.album;
      artist ??= folderHints.artist;

      return LyricSearchHint(
        title: (title == null || title.isEmpty)
            ? p.basenameWithoutExtension(item.name).trim()
            : title,
        artist: _cleanText(artist),
        album: _cleanText(album),
        durationMs: durationMs,
        fromTag: !hasCueMeta && (tag?.hasPrimaryTag ?? false),
        fromCue: hasCueMeta,
      );
    }

    String? title = _cleanText(tag?.title);
    String? artist = _cleanText(tag?.artist) ?? _cleanText(tag?.albumArtist);
    String? album = _cleanText(tag?.album);
    final durationMs = (playerDurationMs != null && playerDurationMs > 0)
        ? playerDurationMs
        : tag?.durationMs;

    final hasAnyTag = title != null || artist != null || album != null;

    // 文件名兜底（当缺少歌名或歌手 tag 时）
    final parsedFile = parseFileName(item.name);
    title ??= parsedFile.title;
    artist ??= parsedFile.artist;

    // 文件夹名兜底（当缺少专辑或歌手 tag 时）
    final folderHints = _extractFolderHints(item.path);
    album ??= folderHints.album;
    artist ??= folderHints.artist;

    return LyricSearchHint(
      title: (title == null || title.isEmpty)
          ? p.basenameWithoutExtension(item.name).trim()
          : title,
      artist: _cleanText(artist),
      album: _cleanText(album),
      durationMs: durationMs,
      fromTag: hasAnyTag,
    );
  }

  /// 从文件名中提取可能的歌手与歌名（例如 `01. 周杰伦 - 七里香 (FLAC).flac`）。
  static ({String title, String? artist}) parseFileName(String fileName) {
    var stem = p.basenameWithoutExtension(fileName).trim();
    stem = stem.replaceFirst(_reLeadingTrack, '');
    stem = stem.replaceAll(_reBracketNoise, ' ');
    stem = stem.replaceAll(RegExp(r'\s+'), ' ').trim();

    if (stem.contains(' - ')) {
      final parts = stem.split(' - ').map((e) => e.trim()).where((e) => e.isNotEmpty).toList();
      if (parts.length >= 2) {
        // 常见格式：Artist - Title
        return (title: parts.sublist(1).join(' - '), artist: parts.first);
      }
    }
    if (stem.contains(' – ') || stem.contains(' — ')) {
      final parts = stem
          .split(RegExp(r'\s+[–—]\s+'))
          .map((e) => e.trim())
          .where((e) => e.isNotEmpty)
          .toList();
      if (parts.length >= 2) {
        return (title: parts.sublist(1).join(' - '), artist: parts.first);
      }
    }
    return (title: stem, artist: null);
  }

  static ({String? album, String? artist}) _extractFolderHints(String fullPath) {
    final normalized = fullPath.replaceAll('\\', '/');
    final dir = p.posix.dirname(normalized);
    if (dir.isEmpty || dir == '.' || dir == '/') {
      return (album: null, artist: null);
    }
    final segments = dir
        .split('/')
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .toList();
    if (segments.isEmpty) return (album: null, artist: null);

    String? album;
    String? artist;

    final parentRaw = segments.last;
    final grandRaw = segments.length >= 2 ? segments[segments.length - 2] : null;
    final isInsideCachedMusic = grandRaw != null &&
        grandRaw.toLowerCase() == 'cached_music';
    final cleanedParentRaw = isInsideCachedMusic
        ? parentRaw.replaceFirst(RegExp(r'_[0-9a-f]{8}$', caseSensitive: false), '').replaceAll('_', ' ')
        : parentRaw;

    final parent = _cleanFolderName(cleanedParentRaw);
    if (parent != null) {
      album = parent;
    }

    if (!isInsideCachedMusic && grandRaw != null) {
      final grand = _cleanFolderName(grandRaw);
      if (grand != null && grand != album) {
        artist = grand;
      }
    }
    return (album: album, artist: artist);
  }

  static String? _cleanFolderName(String raw) {
    var s = raw.replaceAll(_reBracketNoise, ' ').trim();
    s = s.replaceFirst(RegExp(r'^\[\d{4}(?:[.-]\d{1,2})?(?:[.-]\d{1,2})?\]\s*'), '');
    s = s.replaceFirst(RegExp(r'^\(\d{4}\)\s*'), '');
    s = s.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (s.isEmpty || s.length < 2) return null;
    if (_reGenericFolder.hasMatch(s)) return null;
    return s;
  }

  static String? _cleanText(String? raw) {
    if (raw == null) return null;
    final t = raw.replaceAll('\x00', '').replaceAll(RegExp(r'\s+'), ' ').trim();
    if (t.isEmpty) return null;
    final lower = t.toLowerCase();
    if (lower == 'unknown' || lower == 'unknown artist' || lower == 'unknown album') {
      return null;
    }
    return t;
  }

  static Future<AudioTagMetadata> _parseId3v2(
    Uint8List head,
    Future<Uint8List> Function(int offset, int length) readRange,
  ) async {
    final major = head[3];
    if (major < 2 || major > 4) return const AudioTagMetadata();
    final flags = head[5];
    final tagSize = _readSyncSafeInt(head, 6);
    if (tagSize <= 0) return const AudioTagMetadata();

    final total = math.min(tagSize + 10, _maxTagReadBytes);
    Uint8List buf;
    if (total <= head.length) {
      buf = Uint8List.sublistView(head, 0, total);
    } else {
      final rest = await readRange(head.length, total - head.length);
      final builder = BytesBuilder(copy: false)
        ..add(head)
        ..add(rest);
      buf = builder.takeBytes();
    }
    if (buf.length < 10) return const AudioTagMetadata();

    int pos = 10;
    final limit = math.min(buf.length, tagSize + 10);

    // 跳过扩展头
    if ((flags & 0x40) != 0 && pos + 4 <= limit) {
      final extSize = major == 4
          ? _readSyncSafeInt(buf, pos)
          : _readUint32BE(buf, pos);
      pos += major == 4 ? extSize : (extSize + 4);
    }

    String? title;
    String? artist;
    String? album;
    String? albumArtist;
    int? durationMs;

    if (major == 2) {
      while (pos + 6 <= limit) {
        if (buf[pos] == 0) break;
        final id = ascii.decode(buf.sublist(pos, pos + 3), allowInvalid: true);
        final frameSize =
            (buf[pos + 3] << 16) | (buf[pos + 4] << 8) | buf[pos + 5];
        pos += 6;
        if (frameSize <= 0 || pos + frameSize > limit) break;
        final payload = Uint8List.sublistView(buf, pos, pos + frameSize);
        pos += frameSize;
        if (payload.length > 1) {
          final text = _decodeId3String(payload.sublist(1), payload[0]);
          if (id == 'TT2') title ??= _cleanText(text);
          if (id == 'TP1') artist ??= _cleanText(text);
          if (id == 'TAL') album ??= _cleanText(text);
          if (id == 'TP2') albumArtist ??= _cleanText(text);
          if (id == 'TLE') durationMs ??= int.tryParse(text.trim());
        }
      }
    } else {
      while (pos + 10 <= limit) {
        if (buf[pos] == 0) break;
        final id = ascii.decode(buf.sublist(pos, pos + 4), allowInvalid: true);
        final frameSize = major == 4
            ? _readSyncSafeInt(buf, pos + 4)
            : _readUint32BE(buf, pos + 4);
        pos += 10;
        if (frameSize <= 0 || pos + frameSize > limit) break;
        final payload = Uint8List.sublistView(buf, pos, pos + frameSize);
        pos += frameSize;
        if (payload.length > 1) {
          if (id == 'TIT2' || id == 'TPE1' || id == 'TALB' || id == 'TPE2' || id == 'TLEN') {
            final text = _decodeId3String(payload.sublist(1), payload[0]);
            if (id == 'TIT2') title ??= _cleanText(text);
            if (id == 'TPE1') artist ??= _cleanText(text);
            if (id == 'TALB') album ??= _cleanText(text);
            if (id == 'TPE2') albumArtist ??= _cleanText(text);
            if (id == 'TLEN') durationMs ??= int.tryParse(text.trim());
          }
        }
        if (title != null && artist != null && album != null && durationMs != null) {
          break;
        }
      }
    }

    return AudioTagMetadata(
      title: title,
      artist: artist,
      album: album,
      albumArtist: albumArtist,
      durationMs: durationMs,
    );
  }

  static AudioTagMetadata _parseId3v1(Uint8List tail) {
    if (tail.length < 128) return const AudioTagMetadata();
    if (tail[0] != 0x54 || tail[1] != 0x41 || tail[2] != 0x47) {
      return const AudioTagMetadata();
    }
    String readField(int start, int len) =>
        _cleanText(latin1.decode(tail.sublist(start, start + len))) ?? '';

    final t = readField(3, 30);
    final ar = readField(33, 30);
    final al = readField(63, 30);
    return AudioTagMetadata(
      title: t.isEmpty ? null : t,
      artist: ar.isEmpty ? null : ar,
      album: al.isEmpty ? null : al,
    );
  }

  static Future<AudioTagMetadata> _parseFlac(
    Uint8List head,
    int totalSize,
    Future<Uint8List> Function(int offset, int length) readRange,
  ) async {
    int pos = 4;
    int steps = 0;
    String? title;
    String? artist;
    String? album;
    String? albumArtist;
    int? durationMs;

    while (pos + 4 <= totalSize && steps < 32) {
      steps++;
      final hdr = pos + 4 <= head.length
          ? Uint8List.sublistView(head, pos, pos + 4)
          : await readRange(pos, 4);
      if (hdr.length < 4) break;
      final isLast = (hdr[0] & 0x80) != 0;
      final blockType = hdr[0] & 0x7F;
      final blockLen = (hdr[1] << 16) | (hdr[2] << 8) | hdr[3];
      final dataStart = pos + 4;

      // STREAMINFO block (type 0) -> duration
      if (blockType == 0 && blockLen >= 18) {
        final si = dataStart + blockLen <= head.length
            ? Uint8List.sublistView(head, dataStart, dataStart + blockLen)
            : await readRange(dataStart, blockLen);
        if (si.length >= 18) {
          final sampleRate = (si[10] << 12) | (si[11] << 4) | (si[12] >> 4);
          final totalSamples = ((si[13] & 0x0F) << 32) |
              (si[14] << 24) |
              (si[15] << 16) |
              (si[16] << 8) |
              si[17];
          if (sampleRate > 0 && totalSamples > 0) {
            durationMs = ((totalSamples * 1000) / sampleRate).round();
          }
        }
      }

      // VORBIS_COMMENT block (type 4)
      if (blockType == 4 && blockLen > 0 && blockLen <= _maxTagReadBytes) {
        final data = dataStart + blockLen <= head.length
            ? Uint8List.sublistView(head, dataStart, dataStart + blockLen)
            : await readRange(dataStart, blockLen);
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
              if (c + len > data.length) break;
              final entry = utf8.decode(
                Uint8List.sublistView(data, c, c + len),
                allowMalformed: true,
              );
              c += len;
              final eq = entry.indexOf('=');
              if (eq <= 0) continue;
              final k = entry.substring(0, eq).toUpperCase();
              final v = _cleanText(entry.substring(eq + 1));
              if (v == null) continue;
              if (k == 'TITLE') {
                title ??= v;
              } else if (k == 'ARTIST') {
                artist ??= v;
              } else if (k == 'ALBUM') {
                album ??= v;
              } else if (k == 'ALBUMARTIST' || k == 'ALBUM ARTIST') {
                albumArtist ??= v;
              }
            }
          }
        }
        break;
      }

      if (isLast) break;
      pos = dataStart + blockLen;
    }

    return AudioTagMetadata(
      title: title,
      artist: artist,
      album: album,
      albumArtist: albumArtist,
      durationMs: durationMs,
    );
  }

  static Future<AudioTagMetadata> _parseOgg(
    Uint8List head,
    int totalSize,
    Future<Uint8List> Function(int offset, int length) readRange,
  ) async {
    int offset = 0;
    int pagesRead = 0;
    final packetBuf = BytesBuilder(copy: false);
    bool collectingComment = false;

    while (offset + 27 < totalSize && pagesRead < 16) {
      pagesRead++;
      final hdr = offset + 27 <= head.length
          ? Uint8List.sublistView(head, offset, offset + 27)
          : await readRange(offset, 27);
      if (hdr.length < 27) break;
      if (hdr[0] != 0x4F || hdr[1] != 0x67 || hdr[2] != 0x67 || hdr[3] != 0x53) {
        break;
      }
      final segCount = hdr[26];
      final segStart = offset + 27;
      if (segStart + segCount > totalSize) break;
      final segTable = segStart + segCount <= head.length
          ? Uint8List.sublistView(head, segStart, segStart + segCount)
          : await readRange(segStart, segCount);
      if (segTable.length < segCount) break;

      int bodyLen = 0;
      for (int i = 0; i < segCount; i++) {
        bodyLen += segTable[i];
      }
      final bodyStart = segStart + segCount;
      if (bodyStart + bodyLen > totalSize) break;

      // Read page body if we are on page >= 2 or collecting a multi-page comment packet
      if (pagesRead >= 2 || collectingComment) {
        final body = bodyStart + bodyLen <= head.length
            ? Uint8List.sublistView(head, bodyStart, bodyStart + bodyLen)
            : await readRange(bodyStart, bodyLen);
        if (body.length < bodyLen) break;

        int cursor = 0;
        for (int i = 0; i < segCount; i++) {
          final l = segTable[i];
          if (collectingComment) {
            packetBuf.add(Uint8List.sublistView(body, cursor, cursor + l));
            cursor += l;
            if (l < 255) {
              // Comment packet finished!
              return _parseOggCommentPacket(packetBuf.takeBytes());
            }
          } else {
            // Start of a new packet — check for OpusTags or \x03vorbis
            final remaining = bodyLen - cursor;
            if (remaining >= 8 &&
                body[cursor] == 0x4F && // O
                body[cursor + 1] == 0x70 && // p
                body[cursor + 2] == 0x75 && // u
                body[cursor + 3] == 0x73 && // s
                body[cursor + 4] == 0x54 && // T
                body[cursor + 5] == 0x61 && // a
                body[cursor + 6] == 0x67 && // g
                body[cursor + 7] == 0x73) { // s
              collectingComment = true;
              packetBuf.add(Uint8List.sublistView(body, cursor, cursor + l));
              cursor += l;
              if (l < 255) {
                return _parseOggCommentPacket(packetBuf.takeBytes());
              }
            } else if (remaining >= 7 &&
                body[cursor] == 0x03 &&
                body[cursor + 1] == 0x76 && // v
                body[cursor + 2] == 0x6F && // o
                body[cursor + 3] == 0x72 && // r
                body[cursor + 4] == 0x62 && // b
                body[cursor + 5] == 0x69 && // i
                body[cursor + 6] == 0x73) { // s
              collectingComment = true;
              packetBuf.add(Uint8List.sublistView(body, cursor, cursor + l));
              cursor += l;
              if (l < 255) {
                return _parseOggCommentPacket(packetBuf.takeBytes());
              }
            } else {
              cursor += l;
            }
          }
          if (packetBuf.length > _maxTagReadBytes) {
            return const AudioTagMetadata();
          }
        }
      }

      offset = bodyStart + bodyLen;
    }

    if (collectingComment && packetBuf.length > 8) {
      return _parseOggCommentPacket(packetBuf.takeBytes());
    }
    return const AudioTagMetadata();
  }

  static AudioTagMetadata _parseOggCommentPacket(Uint8List packet) {
    int c = 0;
    if (packet.length >= 8 &&
        packet[0] == 0x4F &&
        packet[1] == 0x70 &&
        packet[2] == 0x75 &&
        packet[3] == 0x73 &&
        packet[4] == 0x54 &&
        packet[5] == 0x61 &&
        packet[6] == 0x67 &&
        packet[7] == 0x73) {
      c = 8; // skip "OpusTags"
    } else if (packet.length >= 7 && packet[0] == 0x03) {
      c = 7; // skip "\x03vorbis"
    } else {
      return const AudioTagMetadata();
    }
    if (c + 4 > packet.length) return const AudioTagMetadata();
    final vendorLen = _readUint32LE(packet, c);
    c += 4 + vendorLen;
    if (c + 4 > packet.length) return const AudioTagMetadata();
    final count = _readUint32LE(packet, c);
    c += 4;
    String? title;
    String? artist;
    String? album;
    String? albumArtist;
    for (int i = 0; i < count && c + 4 <= packet.length; i++) {
      final len = _readUint32LE(packet, c);
      c += 4;
      if (c + len > packet.length) break;
      final entry = utf8.decode(
        Uint8List.sublistView(packet, c, c + len),
        allowMalformed: true,
      );
      c += len;
      final eq = entry.indexOf('=');
      if (eq <= 0) continue;
      final k = entry.substring(0, eq).toUpperCase();
      final v = _cleanText(entry.substring(eq + 1));
      if (v == null) continue;
      if (k == 'TITLE') {
        title ??= v;
      } else if (k == 'ARTIST') {
        artist ??= v;
      } else if (k == 'ALBUM') {
        album ??= v;
      } else if (k == 'ALBUMARTIST' || k == 'ALBUM ARTIST') {
        albumArtist ??= v;
      }
    }
    return AudioTagMetadata(
      title: title,
      artist: artist,
      album: album,
      albumArtist: albumArtist,
    );
  }

  static Future<AudioTagMetadata> _parseMp4(
    Uint8List head,
    int totalSize,
    Future<Uint8List> Function(int offset, int length) readRange,
  ) async {
    int offset = 0;
    int steps = 0;
    while (offset + 8 <= totalSize && steps < 24) {
      steps++;
      final hdr = offset + 16 <= head.length
          ? Uint8List.sublistView(head, offset, offset + 16)
          : await readRange(offset, 16);
      if (hdr.length < 8) break;
      final bd = ByteData.sublistView(hdr);
      int boxSize = bd.getUint32(0);
      final type = String.fromCharCodes(hdr.sublist(4, 8));
      int headerLen = 8;
      if (boxSize == 1) {
        if (hdr.length < 16) break;
        boxSize = bd.getUint64(8);
        headerLen = 16;
      } else if (boxSize == 0) {
        boxSize = totalSize - offset;
      }
      if (boxSize < headerLen) break;

      if (type == 'moov') {
        final payloadLen = boxSize - headerLen;
        if (payloadLen <= 0 || payloadLen > _maxTagReadBytes) {
          return const AudioTagMetadata();
        }
        final moov = (offset + boxSize <= head.length)
            ? Uint8List.sublistView(head, offset + headerLen, offset + boxSize)
            : await readRange(offset + headerLen, payloadLen);
        return _parseMp4Moov(moov);
      }
      offset += boxSize;
    }
    return const AudioTagMetadata();
  }

  static AudioTagMetadata _parseMp4Moov(Uint8List moov) {
    final udta = _findMp4SubBox(moov, 0, moov.length, 'udta');
    if (udta == null) return const AudioTagMetadata();
    final meta = _findMp4SubBox(moov, udta.$1, udta.$2, 'meta');
    if (meta == null || meta.$1 + 4 > meta.$2) return const AudioTagMetadata();
    final ilst = _findMp4SubBox(moov, meta.$1 + 4, meta.$2, 'ilst');
    if (ilst == null) return const AudioTagMetadata();

    String? readIlstText(String atomName) {
      final atom = _findMp4SubBox(moov, ilst.$1, ilst.$2, atomName);
      if (atom == null) return null;
      final dataBox = _findMp4SubBox(moov, atom.$1, atom.$2, 'data');
      if (dataBox == null || dataBox.$1 + 8 > dataBox.$2) return null;
      final bytes = Uint8List.sublistView(moov, dataBox.$1 + 8, dataBox.$2);
      return _cleanText(utf8.decode(bytes, allowMalformed: true));
    }

    return AudioTagMetadata(
      title: readIlstText('\u00A9nam'),
      artist: readIlstText('\u00A9ART'),
      album: readIlstText('\u00A9alb'),
      albumArtist: readIlstText('aART'),
    );
  }

  static (int, int)? _findMp4SubBox(
    Uint8List buf,
    int start,
    int end,
    String targetType,
  ) {
    int p = start;
    final bd = ByteData.sublistView(buf);
    while (p + 8 <= end) {
      int size = bd.getUint32(p);
      final type = String.fromCharCodes(buf.sublist(p + 4, p + 8));
      int hdrLen = 8;
      if (size == 1 && p + 16 <= end) {
        size = bd.getUint64(p + 8);
        hdrLen = 16;
      } else if (size == 0) {
        size = end - p;
      }
      if (size < hdrLen || p + size > end) break;
      if (type == targetType) {
        return (p + hdrLen, p + size);
      }
      p += size;
    }
    return null;
  }

  static String _decodeId3String(Uint8List bytes, int enc) {
    if (bytes.isEmpty) return '';
    if (enc == 0) return latin1.decode(bytes).replaceAll('\x00', '');
    if (enc == 3) return utf8.decode(bytes, allowMalformed: true).replaceAll('\x00', '');
    if (enc == 1) {
      if (bytes.length >= 2 && bytes[0] == 0xFE && bytes[1] == 0xFF) {
        return _decodeUtf16(bytes.sublist(2), littleEndian: false);
      }
      if (bytes.length >= 2 && bytes[0] == 0xFF && bytes[1] == 0xFE) {
        return _decodeUtf16(bytes.sublist(2), littleEndian: true);
      }
      return _decodeUtf16(bytes, littleEndian: true);
    }
    if (enc == 2) return _decodeUtf16(bytes, littleEndian: false);
    return utf8.decode(bytes, allowMalformed: true).replaceAll('\x00', '');
  }

  static String _decodeUtf16(Uint8List bytes, {required bool littleEndian}) {
    final len = bytes.length & ~1;
    final units = List<int>.generate(len ~/ 2, (i) {
      final b0 = bytes[i * 2];
      final b1 = bytes[i * 2 + 1];
      return littleEndian ? (b0 | (b1 << 8)) : ((b0 << 8) | b1);
    });
    return String.fromCharCodes(units).replaceAll('\x00', '');
  }

  static int _readSyncSafeInt(Uint8List b, int off) =>
      ((b[off] & 0x7F) << 21) |
      ((b[off + 1] & 0x7F) << 14) |
      ((b[off + 2] & 0x7F) << 7) |
      (b[off + 3] & 0x7F);

  static int _readUint32BE(Uint8List b, int off) =>
      (b[off] << 24) | (b[off + 1] << 16) | (b[off + 2] << 8) | b[off + 3];

  static int _readUint32LE(Uint8List b, int off) =>
      b[off] | (b[off + 1] << 8) | (b[off + 2] << 16) | (b[off + 3] << 24);
}
