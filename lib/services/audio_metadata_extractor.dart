import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import '../models/browser_item.dart';
import 'remote_server_repository.dart';

part 'audio_metadata_parsers.dart';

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
      final ext = p.extension(item.path).toLowerCase();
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

}
