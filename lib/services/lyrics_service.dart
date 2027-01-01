import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import '../models/browser_item.dart';
import 'app_database.dart';
import 'app_logger.dart';
import 'netease_lyric_service.dart';
import 'remote_server_repository.dart';

class LyricWord {
  final Duration start;
  final Duration? end;
  final String text;

  const LyricWord({
    required this.start,
    this.end,
    required this.text,
  });
}

class LyricLine {
  final Duration time;
  final String text;
  final List<LyricWord> words;

  const LyricLine({
    required this.time,
    required this.text,
    this.words = const [],
  });

  bool get hasWordTiming => words.isNotEmpty;
}

class LyricsDocument {
  final List<LyricLine> lines;
  final String? title;
  final String? artist;
  final String source;
  final String? matchedLyricKey;
  final bool isSynced;

  const LyricsDocument({
    required this.lines,
    this.title,
    this.artist,
    required this.source,
    this.matchedLyricKey,
    this.isSynced = true,
  });

  bool get isEmpty => lines.isEmpty;

  /// 二分查找当前播放时间对应的歌词行索引（未开始或纯文本无时间轴时返回 -1）。
  int activeLineIndexAt(Duration position) {
    if (lines.isEmpty || !isSynced) return -1;
    final ms = position.inMilliseconds;
    if (ms < lines.first.time.inMilliseconds) return -1;
    int lo = 0;
    int hi = lines.length - 1;
    int ans = 0;
    while (lo <= hi) {
      final mid = (lo + hi) >> 1;
      if (lines[mid].time.inMilliseconds <= ms) {
        ans = mid;
        lo = mid + 1;
      } else {
        hi = mid - 1;
      }
    }
    return ans;
  }
}

/// 轻量级歌词加载与解析服务（零修改原文件，支持本地与 SMB/WebDAV）：
/// 1) 优先读取同目录同名外挂歌词（.lrc / .elrc / .ttml）；
/// 2) 次优解析音频内嵌歌词标签（ID3v2 USLT、FLAC VORBIS_COMMENT LYRICS、MP4 ©lyr）；
/// 3) 原生支持标准逐行 LRC 与增强型逐字时间戳（<mm:ss.xx> / TTML span）。
class LyricsService {
  LyricsService._();
  static final LyricsService instance = LyricsService._();

  static const int _maxCacheEntries = 32;
  static const int _maxExternalBytes = 512 * 1024;
  static const int _maxEmbeddedReadBytes = 512 * 1024;

  static final RegExp _reLineTime = RegExp(r'\[(\d{1,3}):(\d{1,2})(?:[.:](\d{1,3}))?\]');
  static final RegExp _reWordTime = RegExp(r'<(\d{1,3}):(\d{1,2})(?:[.:](\d{1,3}))?>');
  static final RegExp _reMetaTag = RegExp(r'^\[([a-zA-Z]+):(.*)\]\s*$');
  static final RegExp _reTtmlP = RegExp(
    r'<p\b([^>]*)>([\s\S]*?)</p>',
    caseSensitive: false,
  );
  static final RegExp _reTtmlSpan = RegExp(
    r'<span\b([^>]*)>([\s\S]*?)</span>',
    caseSensitive: false,
  );
  static final RegExp _reAttrBegin = RegExp(r'begin="([^"]+)"', caseSensitive: false);
  static final RegExp _reAttrEnd = RegExp(r'end="([^"]+)"', caseSensitive: false);
  static final RegExp _reHtmlTags = RegExp(r'<[^>]+>');
  static final RegExp _reLangSuffix = RegExp(
    r'[._-](?:chs|cht|zh|cn|tw|hk|jpn|jp|ja|eng|en|kor|ko|tc|sc)$',
    caseSensitive: false,
  );
  static final RegExp _reLeadingTrack = RegExp(
    r'^\s*(?:\[\d{1,3}\]|\d{1,3}\s*[-._\s]+)',
  );
  static final RegExp _reBracketNoise = RegExp(
    r'[\[\(（【][^\]\)）】]*?(?:flac|mp3|wav|aac|alac|lossless|hi-?res|live|remaster(?:ed)?|acoustic|instrumental|ver\.?|version|edit|mix|ost|\d{4})[^\]\)）】]*?[\]\)）】]',
    caseSensitive: false,
  );
  static final RegExp _reSeparators = RegExp(r'[-_.,、，。·\s]+');

  static const Set<String> lyricExtensions = {'.elrc', '.lrc', '.ttml'};
  static const String overrideOff = '__off__';
  static const String overrideEmbedded = '__embedded__';
  static const String overrideNetease = '__netease__';
  static const double defaultFuzzyThreshold = 0.55;

  final Map<String, LyricsDocument?> _cache = {};

  static bool isLyricFile(BrowserItem item) =>
      !item.isDirectory && lyricExtensions.contains(p.extension(item.name).toLowerCase());

  static List<BrowserItem> listSiblingLyrics(List<BrowserItem> siblingItems) =>
      siblingItems.where(isLyricFile).toList();

  static String _overrideKvKey(String audioCacheKey) => 'lyric_override_$audioCacheKey';
  static String _offsetKvKey(String audioCacheKey) => 'lyric_offset_$audioCacheKey';

  Future<int> getOffsetMs(BrowserItem item) async {
    final raw = await AppDatabase.instance.getKv(_offsetKvKey(item.cacheKey));
    return int.tryParse(raw ?? '') ?? 0;
  }

  Future<void> setOffsetMs(BrowserItem item, int offsetMs) async {
    if (offsetMs == 0) {
      await AppDatabase.instance.removeKv(_offsetKvKey(item.cacheKey));
    } else {
      await AppDatabase.instance.setKv(_offsetKvKey(item.cacheKey), '$offsetMs');
    }
  }

  Future<String?> getOverride(BrowserItem item) =>
      AppDatabase.instance.getKv(_overrideKvKey(item.cacheKey));

  void invalidateCache(String cacheKey) {
    _cache.remove(cacheKey);
  }

  void putCache(String cacheKey, LyricsDocument doc) {
    if (_cache.length >= _maxCacheEntries) {
      _cache.remove(_cache.keys.first);
    }
    _cache[cacheKey] = doc;
  }

  Future<void> setOverride(BrowserItem item, String? value) async {
    _cache.remove(item.cacheKey);
    if (value == null || value.isEmpty) {
      await AppDatabase.instance.removeKv(_overrideKvKey(item.cacheKey));
    } else {
      await AppDatabase.instance.setKv(_overrideKvKey(item.cacheKey), value);
    }
  }

  /// 去除扩展名与末尾语言标记（用于第一轮精确同名匹配）。
  static String exactStemOf(String fileName) {
    final base = p.basenameWithoutExtension(fileName).trim().toLowerCase();
    return base.replaceAll(_reLangSuffix, '').trim();
  }

  /// 清洗文件名用于 Bigram Dice 模糊匹配。
  static String normalizeForMatch(String fileName) {
    var s = p.basenameWithoutExtension(fileName).trim().toLowerCase();
    s = s.replaceAll(_reLangSuffix, '');
    s = s.replaceFirst(_reLeadingTrack, '');
    s = s.replaceAll(_reBracketNoise, ' ');
    s = s.replaceAll(_reSeparators, ' ').trim();
    return s;
  }

  /// Bigram Dice 相似度系数（忽略空白字符，同时兼容中日文与英文）。
  static double bigramDiceSimilarity(String rawA, String rawB) {
    final a = rawA.replaceAll(RegExp(r'\s+'), '');
    final b = rawB.replaceAll(RegExp(r'\s+'), '');
    if (a.isEmpty || b.isEmpty) return 0.0;
    if (a == b) return 1.0;
    if (a.length < 2 || b.length < 2) return 0.0;

    final bigramsA = <String, int>{};
    for (int i = 0; i < a.length - 1; i++) {
      final g = a.substring(i, i + 2);
      bigramsA[g] = (bigramsA[g] ?? 0) + 1;
    }

    int intersection = 0;
    final totalB = b.length - 1;
    for (int i = 0; i < totalB; i++) {
      final g = b.substring(i, i + 2);
      final count = bigramsA[g] ?? 0;
      if (count > 0) {
        intersection++;
        bigramsA[g] = count - 1;
      }
    }
    return (2.0 * intersection) / ((a.length - 1) + totalB);
  }

  /// 两轮外挂歌词匹配：
  /// 第一轮：精确同名匹配（含去语言后缀），已匹配的音频与歌词排除出第二轮；
  /// 第二轮：对剩余项使用 Bigram Dice 计算相似度，按分数降序做 1 对 1 贪心匹配。
  static Map<String, BrowserItem> matchDirectoryLyrics(
    List<BrowserItem> siblingItems, {
    double threshold = defaultFuzzyThreshold,
  }) {
    final audios = siblingItems.where((e) => e.isAudio).toList();
    final lyrics = listSiblingLyrics(siblingItems);
    if (audios.isEmpty || lyrics.isEmpty) return {};

    // 按扩展名优先级排序：.elrc > .lrc > .ttml
    int extRank(BrowserItem it) {
      final e = p.extension(it.name).toLowerCase();
      if (e == '.elrc') return 0;
      if (e == '.lrc') return 1;
      return 2;
    }

    lyrics.sort((a, b) => extRank(a).compareTo(extRank(b)));

    final result = <String, BrowserItem>{};
    final usedAudioKeys = <String>{};
    final usedLyricKeys = <String>{};

    // 第一轮：精确同名匹配
    for (final audio in audios) {
      final audioStem = p.basenameWithoutExtension(audio.name).trim().toLowerCase();
      final audioCleanStem = exactStemOf(audio.name);
      BrowserItem? hit;
      for (final lyr in lyrics) {
        if (usedLyricKeys.contains(lyr.cacheKey)) continue;
        final lyrStem = p.basenameWithoutExtension(lyr.name).trim().toLowerCase();
        if (lyrStem == audioStem || exactStemOf(lyr.name) == audioCleanStem) {
          hit = lyr;
          break;
        }
      }
      if (hit != null) {
        result[audio.cacheKey] = hit;
        usedAudioKeys.add(audio.cacheKey);
        usedLyricKeys.add(hit.cacheKey);
      }
    }

    // 第二轮：仅对未匹配项执行 Bigram Dice 模糊匹配（1 对 1 贪心分配）
    final remainAudios = audios.where((a) => !usedAudioKeys.contains(a.cacheKey)).toList();
    final remainLyrics = lyrics.where((l) => !usedLyricKeys.contains(l.cacheKey)).toList();
    if (remainAudios.isEmpty || remainLyrics.isEmpty) return result;

    final candidates = <({BrowserItem audio, BrowserItem lyric, double score})>[];
    for (final audio in remainAudios) {
      final normA = normalizeForMatch(audio.name);
      for (final lyr in remainLyrics) {
        final normL = normalizeForMatch(lyr.name);
        final score = bigramDiceSimilarity(normA, normL);
        if (score >= threshold) {
          candidates.add((audio: audio, lyric: lyr, score: score));
        }
      }
    }

    candidates.sort((a, b) {
      final cmp = b.score.compareTo(a.score);
      if (cmp != 0) return cmp;
      return extRank(a.lyric).compareTo(extRank(b.lyric));
    });

    for (final c in candidates) {
      if (usedAudioKeys.contains(c.audio.cacheKey) ||
          usedLyricKeys.contains(c.lyric.cacheKey)) {
        continue;
      }
      result[c.audio.cacheKey] = c.lyric;
      usedAudioKeys.add(c.audio.cacheKey);
      usedLyricKeys.add(c.lyric.cacheKey);
      AppLogger.instance.log(
        'LYRICS',
        '模糊匹配歌词(Bigram Dice=${c.score.toStringAsFixed(2)}): ${c.audio.name} <-> ${c.lyric.name}',
      );
    }

    return result;
  }

  Future<LyricsDocument?> loadFor(
    BrowserItem item, {
    List<BrowserItem> siblingItems = const [],
    bool forceReload = false,
  }) async {
    if (!item.isAudio) return null;
    final key = item.cacheKey;
    if (!forceReload && _cache.containsKey(key)) return _cache[key];

    LyricsDocument? doc;
    try {
      final override = await getOverride(item);
      if (override == overrideOff || override == '__none__') {
        _cache[key] = null;
        return null;
      }
      if (override == overrideEmbedded) {
        doc = await _tryEmbeddedLyrics(item);
      } else if (override == overrideNetease) {
        doc = await _tryNeteaseCached(item, sourcePrefix: 'manual:netease');
      } else if (override != null && override.isNotEmpty) {
        final picked = siblingItems
            .where((s) => s.cacheKey == override || s.path == override)
            .toList();
        if (picked.isNotEmpty) {
          doc = await _loadExternalItem(picked.first, sourcePrefix: 'manual');
        }
      }

      if (doc == null && override != overrideEmbedded) {
        if (override != overrideNetease) {
          doc = await _tryExternalSibling(item, siblingItems);
          doc ??= await _tryEmbeddedLyrics(item);
        }
        doc ??= await _tryNeteaseCached(item);
      }
    } catch (e) {
      AppLogger.instance.log('LYRICS', '加载歌词异常(${item.name}): $e');
    }

    if (_cache.length >= _maxCacheEntries) {
      _cache.remove(_cache.keys.first);
    }
    _cache[key] = doc;
    if (doc != null && doc.lines.isNotEmpty) {
      AppLogger.instance.log(
        'LYRICS',
        '加载歌词成功: ${item.name} (${doc.lines.length} 行, 来源=${doc.source})',
      );
    }
    return doc;
  }

  Future<LyricsDocument?> _loadExternalItem(
    BrowserItem matched, {
    String sourcePrefix = 'external',
  }) async {
    if (matched.size > _maxExternalBytes) return null;
    final bytes = await RemoteServerRepository.instance.readFileBytes(matched);
    if (bytes == null || bytes.isEmpty) return null;
    final ext = p.extension(matched.name).toLowerCase();
    final text = _decodeTextBytes(bytes);
    final rawDoc = ext == '.ttml'
        ? parseTtml(text, source: '$sourcePrefix:$ext')
        : parseLrc(text, source: '$sourcePrefix:$ext');
    if (rawDoc == null || rawDoc.lines.isEmpty) return null;
    return LyricsDocument(
      lines: rawDoc.lines,
      title: rawDoc.title,
      artist: rawDoc.artist,
      source: rawDoc.source,
      matchedLyricKey: matched.cacheKey,
      isSynced: rawDoc.isSynced,
    );
  }

  Future<LyricsDocument?> _tryExternalSibling(
    BrowserItem item,
    List<BrowserItem> siblingItems,
  ) async {
    final matches = matchDirectoryLyrics(siblingItems);
    final matched = matches[item.cacheKey];
    if (matched != null) {
      final doc = await _loadExternalItem(matched);
      if (doc != null) return doc;
    }

    // 兜底：本地目录直读同名外挂歌词（兼容未传全量 siblingItems 的场景）
    if (item.sourceType == MediaSourceType.local) {
      const exts = ['.elrc', '.lrc', '.ttml'];
      final dir = p.dirname(item.path);
      final base = p.basenameWithoutExtension(item.name);
      for (final ext in exts) {
        final candidate = File(p.join(dir, '$base$ext'));
        if (!await candidate.exists()) continue;
        final len = await candidate.length();
        if (len <= 0 || len > _maxExternalBytes) continue;
        final bytes = await candidate.readAsBytes();
        final text = _decodeTextBytes(bytes);
        final doc = ext == '.ttml'
            ? parseTtml(text, source: 'external:$ext')
            : parseLrc(text, source: 'external:$ext');
        if (doc != null && doc.lines.isNotEmpty) return doc;
      }
    }
    return null;
  }

  Future<LyricsDocument?> _tryNeteaseCached(
    BrowserItem item, {
    String sourcePrefix = 'netease:lrc',
  }) async {
    final text = await NeteaseLyricService.instance.readCachedLrc(item);
    if (text == null || text.isEmpty) return null;
    final doc = parseLrc(text, source: sourcePrefix);
    if (doc == null || doc.lines.isEmpty) return null;
    return doc;
  }

  Future<LyricsDocument?> _tryEmbeddedLyrics(BrowserItem item) async {
    RandomAccessFile? raf;
    try {
      int totalSize = item.size;
      if (item.sourceType == MediaSourceType.local) {
        final f = File(item.path);
        if (!await f.exists()) return null;
        raf = await f.open(mode: FileMode.read);
        totalSize = await raf.length();
      }
      if (totalSize <= 16) return null;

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
      if (head.length < 12) return null;

      String? raw;
      String? artist;
      String? title;
      String src = 'embedded';

      // MP3 ID3v2 (USLT / TIT2 / TPE1)
      if (head[0] == 0x49 && head[1] == 0x44 && head[2] == 0x33) {
        final parsed = await _parseId3v2Text(head, readRange);
        raw = parsed.lyrics;
        title = parsed.title;
        artist = parsed.artist;
        src = 'embedded:id3';
      }
      // FLAC VORBIS_COMMENT (LYRICS / UNSYNCEDLYRICS)
      else if (head[0] == 0x66 &&
          head[1] == 0x4C &&
          head[2] == 0x61 &&
          head[3] == 0x43) {
        final parsed = await _parseFlacVorbisLyrics(head, readRange);
        raw = parsed.lyrics;
        title = parsed.title;
        artist = parsed.artist;
        src = 'embedded:flac';
      }

      if (raw != null && raw.trim().isNotEmpty) {
        final trimmed = raw.trim();
        final doc = trimmed.startsWith('<') && trimmed.contains('<p')
            ? parseTtml(trimmed, source: src)
            : parseLrc(trimmed, source: src, fallbackTitle: title, fallbackArtist: artist);
        if (doc != null && doc.lines.isNotEmpty) return doc;
      }
      return null;
    } finally {
      await raf?.close();
    }
  }

  Future<({String? lyrics, String? title, String? artist})> _parseId3v2Text(
    Uint8List head,
    Future<Uint8List> Function(int offset, int length) readRange,
  ) async {
    final version = head[3];
    final tagSize = _readSyncSafeInt(head, 6);
    final total = math.min(tagSize + 10, _maxEmbeddedReadBytes);
    final buf = total <= head.length ? head : await readRange(0, total);
    if (buf.length < 10) return (lyrics: null, title: null, artist: null);

    int pos = 10;
    final limit = math.min(buf.length, tagSize + 10);
    String? lyrics;
    String? title;
    String? artist;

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

      if (frameId == 'USLT' && payload.length > 4) {
        final enc = payload[0];
        // skip encoding(1) + lang(3) + content descriptor
        final descEnd = _findTerminator(payload, 4, enc);
        final textBytes = descEnd >= 0 ? Uint8List.sublistView(payload, descEnd) : Uint8List.sublistView(payload, 4);
        lyrics ??= _decodeId3String(textBytes, enc);
      } else if (frameId == 'TIT2' && payload.length > 1) {
        title ??= _decodeId3String(Uint8List.sublistView(payload, 1), payload[0]).trim();
      } else if (frameId == 'TPE1' && payload.length > 1) {
        artist ??= _decodeId3String(Uint8List.sublistView(payload, 1), payload[0]).trim();
      }
      if (lyrics != null && title != null && artist != null) break;
    }
    return (lyrics: lyrics, title: title, artist: artist);
  }

  Future<({String? lyrics, String? title, String? artist})> _parseFlacVorbisLyrics(
    Uint8List head,
    Future<Uint8List> Function(int offset, int length) readRange,
  ) async {
    int pos = 4;
    String? lyrics;
    String? title;
    String? artist;
    while (pos + 4 <= head.length) {
      final header = head[pos];
      final isLast = (header & 0x80) != 0;
      final blockType = header & 0x7F;
      final blockLen = (head[pos + 1] << 16) | (head[pos + 2] << 8) | head[pos + 3];
      pos += 4;
      if (blockType == 4 && blockLen > 0 && blockLen <= _maxEmbeddedReadBytes) {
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
              if (c + len > data.length) break;
              final entry = utf8.decode(Uint8List.sublistView(data, c, c + len), allowMalformed: true);
              c += len;
              final eq = entry.indexOf('=');
              if (eq <= 0) continue;
              final k = entry.substring(0, eq).toUpperCase();
              final v = entry.substring(eq + 1);
              if ((k == 'LYRICS' || k == 'UNSYNCEDLYRICS') && lyrics == null) {
                lyrics = v;
              } else if (k == 'TITLE' && title == null) {
                title = v.trim();
              } else if (k == 'ARTIST' && artist == null) {
                artist = v.trim();
              }
            }
          }
        }
        break;
      }
      pos += blockLen;
      if (isLast || pos > _maxEmbeddedReadBytes) break;
    }
    return (lyrics: lyrics, title: title, artist: artist);
  }

  /// 解析标准 LRC 与增强型逐字 LRC（`<mm:ss.xx>word`）。
  static LyricsDocument? parseLrc(
    String raw, {
    String source = 'lrc',
    String? fallbackTitle,
    String? fallbackArtist,
  }) {
    String? title = fallbackTitle;
    String? artist = fallbackArtist;
    int offsetMs = 0;
    final parsed = <LyricLine>[];
    final plainLines = <String>[];

    for (final rawLine in const LineSplitter().convert(raw)) {
      final line = rawLine.trim();
      if (line.isEmpty) continue;

      final timeMatches = _reLineTime.allMatches(line).toList();
      if (timeMatches.isEmpty) {
        final meta = _reMetaTag.firstMatch(line);
        if (meta != null) {
          final k = (meta.group(1) ?? '').toLowerCase();
          final v = (meta.group(2) ?? '').trim();
          if (k == 'ti' && v.isNotEmpty) title = v;
          if (k == 'ar' && v.isNotEmpty) artist = v;
          if (k == 'offset') offsetMs = int.tryParse(v) ?? 0;
          continue;
        }
        final cleaned = line.replaceAll(_reWordTime, '').trim();
        if (cleaned.isNotEmpty) {
          plainLines.add(cleaned);
        }
        continue;
      }

      final afterTags = line.substring(timeMatches.last.end);
      final words = _parseEnhancedWords(afterTags, offsetMs);
      final plainText = words.isNotEmpty
          ? words.map((w) => w.text).join().trim()
          : afterTags.replaceAll(_reWordTime, '').trim();

      for (final m in timeMatches) {
        final baseMs = _matchToMs(m) + offsetMs;
        final t = Duration(milliseconds: math.max(0, baseMs));
        parsed.add(LyricLine(
          time: t,
          text: plainText,
          words: timeMatches.length == 1 ? words : const [],
        ));
      }
    }

    if (parsed.isNotEmpty) {
      parsed.sort((a, b) => a.time.compareTo(b.time));
      return LyricsDocument(
        lines: parsed,
        title: title,
        artist: artist,
        source: source,
        isSynced: true,
      );
    }

    if (plainLines.isNotEmpty) {
      return LyricsDocument(
        lines: plainLines
            .map((t) => LyricLine(time: Duration.zero, text: t))
            .toList(),
        title: title,
        artist: artist,
        source: source,
        isSynced: false,
      );
    }

    return null;
  }

  static List<LyricWord> _parseEnhancedWords(String text, int offsetMs) {
    final matches = _reWordTime.allMatches(text).toList();
    if (matches.isEmpty) return const [];
    final words = <LyricWord>[];
    for (int i = 0; i < matches.length; i++) {
      final m = matches[i];
      final startMs = math.max(0, _matchToMs(m) + offsetMs);
      final endMs = i + 1 < matches.length
          ? math.max(startMs, _matchToMs(matches[i + 1]) + offsetMs)
          : null;
      final segEnd = i + 1 < matches.length ? matches[i + 1].start : text.length;
      final seg = text.substring(m.end, segEnd);
      if (seg.isEmpty) continue;
      words.add(LyricWord(
        start: Duration(milliseconds: startMs),
        end: endMs != null ? Duration(milliseconds: endMs) : null,
        text: seg,
      ));
    }
    return words;
  }

  /// 轻量 TTML 解析（支持 `<p begin="...">` 与逐字 `<span begin="..." end="...">`）。
  static LyricsDocument? parseTtml(String raw, {String source = 'ttml'}) {
    final lines = <LyricLine>[];
    for (final pm in _reTtmlP.allMatches(raw)) {
      final attrs = pm.group(1) ?? '';
      final body = pm.group(2) ?? '';
      final bm = _reAttrBegin.firstMatch(attrs);
      final pTime = bm != null ? _parseClockTime(bm.group(1) ?? '') : null;
      if (pTime == null) continue;

      final words = <LyricWord>[];
      for (final sm in _reTtmlSpan.allMatches(body)) {
        final sAttrs = sm.group(1) ?? '';
        final sText = _unescapeXml((sm.group(2) ?? '').replaceAll(_reHtmlTags, ''));
        final sbm = _reAttrBegin.firstMatch(sAttrs);
        final sem = _reAttrEnd.firstMatch(sAttrs);
        final wStart = sbm != null ? _parseClockTime(sbm.group(1) ?? '') : null;
        final wEnd = sem != null ? _parseClockTime(sem.group(1) ?? '') : null;
        if (wStart != null && sText.isNotEmpty) {
          words.add(LyricWord(start: wStart, end: wEnd, text: sText));
        }
      }

      final plain = words.isNotEmpty
          ? words.map((w) => w.text).join().trim()
          : _unescapeXml(body.replaceAll(_reHtmlTags, '')).trim();
      lines.add(LyricLine(time: pTime, text: plain, words: words));
    }
    if (lines.isEmpty) return null;
    lines.sort((a, b) => a.time.compareTo(b.time));
    return LyricsDocument(lines: lines, source: source);
  }

  static int _matchToMs(RegExpMatch m) {
    final min = int.tryParse(m.group(1) ?? '0') ?? 0;
    final sec = int.tryParse(m.group(2) ?? '0') ?? 0;
    final fracRaw = m.group(3) ?? '0';
    int ms = 0;
    if (fracRaw.length == 1) {
      ms = (int.tryParse(fracRaw) ?? 0) * 100;
    } else if (fracRaw.length == 2) {
      ms = (int.tryParse(fracRaw) ?? 0) * 10;
    } else {
      ms = int.tryParse(fracRaw.substring(0, math.min(3, fracRaw.length))) ?? 0;
    }
    return (min * 60 + sec) * 1000 + ms;
  }

  static Duration? _parseClockTime(String raw) {
    final s = raw.trim();
    if (s.endsWith('ms')) {
      final v = double.tryParse(s.substring(0, s.length - 2));
      return v != null ? Duration(milliseconds: v.round()) : null;
    }
    if (s.endsWith('s')) {
      final v = double.tryParse(s.substring(0, s.length - 1));
      return v != null ? Duration(milliseconds: (v * 1000).round()) : null;
    }
    final parts = s.split(':');
    if (parts.length == 3) {
      final h = int.tryParse(parts[0]) ?? 0;
      final m = int.tryParse(parts[1]) ?? 0;
      final sec = double.tryParse(parts[2]) ?? 0;
      return Duration(milliseconds: ((h * 3600 + m * 60) * 1000 + sec * 1000).round());
    }
    if (parts.length == 2) {
      final m = int.tryParse(parts[0]) ?? 0;
      final sec = double.tryParse(parts[1]) ?? 0;
      return Duration(milliseconds: (m * 60 * 1000 + sec * 1000).round());
    }
    return null;
  }

  static String _decodeTextBytes(Uint8List bytes) {
    if (bytes.length >= 3 && bytes[0] == 0xEF && bytes[1] == 0xBB && bytes[2] == 0xBF) {
      return utf8.decode(Uint8List.sublistView(bytes, 3), allowMalformed: true);
    }
    if (bytes.length >= 2 && bytes[0] == 0xFF && bytes[1] == 0xFE) {
      return _decodeUtf16(Uint8List.sublistView(bytes, 2), littleEndian: true);
    }
    if (bytes.length >= 2 && bytes[0] == 0xFE && bytes[1] == 0xFF) {
      return _decodeUtf16(Uint8List.sublistView(bytes, 2), littleEndian: false);
    }
    try {
      return utf8.decode(bytes);
    } catch (_) {
      return latin1.decode(bytes);
    }
  }

  static String _decodeId3String(Uint8List bytes, int enc) {
    if (bytes.isEmpty) return '';
    if (enc == 0) return latin1.decode(bytes).replaceAll('\x00', '');
    if (enc == 3) return utf8.decode(bytes, allowMalformed: true).replaceAll('\x00', '');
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
    return String.fromCharCodes(units).replaceAll('\x00', '');
  }

  static int _findTerminator(Uint8List buf, int start, int enc) {
    if (enc == 1 || enc == 2) {
      for (int i = start; i + 1 < buf.length; i += 2) {
        if (buf[i] == 0 && buf[i + 1] == 0) return i + 2;
      }
      return -1;
    }
    for (int i = start; i < buf.length; i++) {
      if (buf[i] == 0) return i + 1;
    }
    return -1;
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

  static String _unescapeXml(String s) => s
      .replaceAll('&amp;', '&')
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll('&quot;', '"')
      .replaceAll('&#39;', "'");
}
