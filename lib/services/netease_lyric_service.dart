import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../models/browser_item.dart';
import '../utils/cache_key_utils.dart';
import 'app_database.dart';
import 'app_logger.dart';
import 'audio_metadata_extractor.dart';
import 'lyrics_service.dart';

/// 网易云搜索结果候选项（含匹配评分）。
class NeteaseSongCandidate {
  final int id;
  final String name;
  final List<String> artists;
  final String album;
  final int durationMs;
  final double matchScore; // 0.0 .. 1.0

  const NeteaseSongCandidate({
    required this.id,
    required this.name,
    required this.artists,
    required this.album,
    required this.durationMs,
    this.matchScore = 0.0,
  });

  String get artistText => artists.join(' / ');

  int get matchPercent => (matchScore.clamp(0.0, 1.0) * 100).round();

  String get formattedDuration {
    if (durationMs <= 0) return '';
    final sec = (durationMs / 1000).round();
    final m = sec ~/ 60;
    final s = sec % 60;
    return '$m:${s.toString().padLeft(2, '0')}';
  }

  NeteaseSongCandidate withScore(double score) => NeteaseSongCandidate(
        id: id,
        name: name,
        artists: artists,
        album: album,
        durationMs: durationMs,
        matchScore: score,
      );
}

/// 本地已下载的网易云歌词元信息。
class SavedOnlineLyricMeta {
  final int songId;
  final String title;
  final String artist;
  final String album;
  final int durationMs;
  final double score;
  final String savedPath;
  final int updatedAtMs;

  /// 内存瞬态字段：刚下载完成时直接透传 LRC 文本，避免播放器立即回读磁盘或重探 SMB/Tag。
  final String? rawLrc;

  const SavedOnlineLyricMeta({
    required this.songId,
    required this.title,
    required this.artist,
    required this.album,
    required this.durationMs,
    required this.score,
    required this.savedPath,
    required this.updatedAtMs,
    this.rawLrc,
  });

  int get matchPercent => (score.clamp(0.0, 1.0) * 100).round();

  Map<String, dynamic> toJson() => {
        'songId': songId,
        'title': title,
        'artist': artist,
        'album': album,
        'durationMs': durationMs,
        'score': score,
        'savedPath': savedPath,
        'updatedAtMs': updatedAtMs,
      };

  factory SavedOnlineLyricMeta.fromJson(Map<String, dynamic> json) =>
      SavedOnlineLyricMeta(
        songId: (json['songId'] as num?)?.toInt() ?? 0,
        title: json['title'] as String? ?? '',
        artist: json['artist'] as String? ?? '',
        album: json['album'] as String? ?? '',
        durationMs: (json['durationMs'] as num?)?.toInt() ?? 0,
        score: (json['score'] as num?)?.toDouble() ?? 0.0,
        savedPath: json['savedPath'] as String? ?? '',
        updatedAtMs: (json['updatedAtMs'] as num?)?.toInt() ?? 0,
      );
}

/// 实验性网易云歌词搜索、智能匹配与本地 LRC 缓存服务。
///
/// 使用网易云公开歌词接口：
/// `GET https://music.163.com/api/song/lyric?os=pc&id=歌曲ID&lv=-1&tv=-1&kv=-1`
class NeteaseLyricService {
  NeteaseLyricService._();
  static final NeteaseLyricService instance = NeteaseLyricService._();

  static const String _cacheSubDir = 'online_lyrics';
  static const String _metaKvPrefix = 'netease_lyric_meta_';
  static const double autoMatchMinScore = 0.38;
  static const Duration _httpTimeout = Duration(seconds: 10);
  static const String _userAgent =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36';

  static final RegExp _reVersionTag = RegExp(
    r'(?:\blive\b|\bcover\b|\bremix\b|\bkaraoke\b|\binstrumental\b|\bdj\b|伴奏|翻唱|纯音乐|卡拉ok|现场版?|演唱会)',
    caseSensitive: false,
  );
  static final RegExp _reStripNoise = RegExp(
    r'[\[\(（【][^\]\)）】]*[\]\)）】]',
  );
  static final RegExp _rePunct = RegExp(r'[\s\-_.,、，。·!！?？:：;；/\\|"' r"'" r'~`]+');

  /// 单曲并发去重：同一首歌在后台自动下载中时不重复发起网络请求。
  final Map<String, Future<SavedOnlineLyricMeta?>> _inFlight = {};

  /// 广播流：歌词文件写盘并解析成功后立即推送给所有播放页面，确保界面无延迟刷新。
  final StreamController<
      ({String cacheKey, LyricsDocument? doc, SavedOnlineLyricMeta meta})>
      _savedController = StreamController.broadcast();

  Stream<({String cacheKey, LyricsDocument? doc, SavedOnlineLyricMeta meta})>
      get onLyricSaved => _savedController.stream;

  static String _metaKvKey(String cacheKey) => '$_metaKvPrefix$cacheKey';

  Future<Directory> _cacheDir() async {
    final base = await getApplicationSupportDirectory();
    final dir = Directory(p.join(base.path, _cacheSubDir));
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    return dir;
  }

  Future<File> _lrcFileFor(String cacheKey) async {
    final dir = await _cacheDir();
    final stem = CacheKeyUtils.safeFileStem(cacheKey);
    return File(p.join(dir.path, '$stem.lrc'));
  }

  /// 读取本地缓存的网易云歌词元信息。
  Future<SavedOnlineLyricMeta?> getSavedMeta(BrowserItem item) async {
    final raw = await AppDatabase.instance.getKv(_metaKvKey(item.cacheKey));
    if (raw == null || raw.isEmpty) return null;
    try {
      return SavedOnlineLyricMeta.fromJson(
        jsonDecode(raw) as Map<String, dynamic>,
      );
    } catch (_) {
      return null;
    }
  }

  /// 读取本地已缓存的 LRC 文本内容（不存在或为空返回 null）。
  Future<String?> readCachedLrc(BrowserItem item) async {
    try {
      final f = await _lrcFileFor(item.cacheKey);
      if (!await f.exists()) return null;
      final len = await f.length();
      if (len <= 0 || len > 512 * 1024) return null;
      final content = await f.readAsString(encoding: utf8);
      return content.trim().isEmpty ? null : content;
    } catch (_) {
      return null;
    }
  }

  /// 删除单曲已下载的本地网易云 LRC 缓存。
  Future<void> removeCachedForItem(BrowserItem item) async {
    try {
      final f = await _lrcFileFor(item.cacheKey);
      if (await f.exists()) {
        await f.delete();
      }
    } catch (e) {
      AppLogger.instance.log('NETEASE_LYRIC_SERVICE', '捕获异常(L195): $e');
    }
    await AppDatabase.instance.removeKv(_metaKvKey(item.cacheKey));
    AppLogger.instance.log('LYRICS', '已清除本地在线歌词缓存: ${item.name}');
  }

  /// 统计本地已下载歌词的文件数与总字节数。
  Future<({int fileCount, int totalBytes})> getCacheStats() async {
    try {
      final dir = await _cacheDir();
      int count = 0;
      int bytes = 0;
      await for (final entity in dir.list(followLinks: false)) {
        if (entity is File && entity.path.toLowerCase().endsWith('.lrc')) {
          count++;
          bytes += await entity.length();
        }
      }
      return (fileCount: count, totalBytes: bytes);
    } catch (_) {
      return (fileCount: 0, totalBytes: 0);
    }
  }

  /// 清空全部本地下载的在线 LRC 歌词缓存。
  Future<int> clearAllCache() async {
    int deleted = 0;
    try {
      final dir = await _cacheDir();
      if (await dir.exists()) {
        await for (final entity in dir.list(followLinks: false)) {
          if (entity is File) {
            try {
              await entity.delete();
              deleted++;
            } catch (e) {
              AppLogger.instance.log('NETEASE_LYRIC_SERVICE', '捕获异常(L229): $e');
            }
          }
        }
      }
    } catch (e) {
      AppLogger.instance.log('LYRICS', '清理在线歌词缓存异常: $e');
    }
    AppLogger.instance.log('LYRICS', '已清空在线歌词缓存: $deleted 个文件');
    return deleted;
  }

  /// 提取用于搜索的歌曲线索（CUE 轨道优先使用 CUE 元数据，否则优先文件内 tag）。
  Future<LyricSearchHint> buildSearchHint(
    BrowserItem item, {
    int? playerDurationMs,
  }) async {
    final hasCueTitle =
        item.isCueTrack && (item.cueTitle?.trim().isNotEmpty ?? false);
    final tag = hasCueTitle
        ? null
        : await AudioMetadataExtractor.extract(item);
    final hint = AudioMetadataExtractor.resolveSearchHint(
      item,
      tag: tag,
      playerDurationMs: playerDurationMs,
    );
    AppLogger.instance.log(
      'LYRICS',
      '提取搜索线索(${item.name}): fromCue=${hint.fromCue}, fromTag=${hint.fromTag}, title="${hint.title}", artist="${hint.artist ?? ''}", album="${hint.album ?? ''}", durationMs=${hint.durationMs}',
    );
    return hint;
  }

  /// 自动模糊搜索 -> 算法评分选最高 -> 下载 LRC 并保存到本地。
  Future<SavedOnlineLyricMeta?> autoMatchAndDownload(
    BrowserItem item, {
    int? playerDurationMs,
  }) {
    final key = item.cacheKey;
    final existing = _inFlight[key];
    if (existing != null) return existing;

    final task = _doAutoMatchAndDownload(item, playerDurationMs: playerDurationMs)
        .whenComplete(() => _inFlight.remove(key));
    _inFlight[key] = task;
    return task;
  }

  Future<SavedOnlineLyricMeta?> _doAutoMatchAndDownload(
    BrowserItem item, {
    int? playerDurationMs,
  }) async {
    final hint = await buildSearchHint(item, playerDurationMs: playerDurationMs);
    final queries = hint.buildSearchQueries();
    if (queries.isEmpty) {
      AppLogger.instance.log('LYRICS', '无法生成搜索关键词，跳过自动下载: ${item.name}');
      return null;
    }

    final mergedById = <int, NeteaseSongCandidate>{};
    for (final q in queries) {
      final list = await searchSongs(q, limit: 10);
      for (final s in list) {
        mergedById.putIfAbsent(s.id, () => s);
      }
      // 如果第一个高优先级关键词已经找到非常高分的匹配，直接提前收敛节省网络往返
      final scoredSoFar = _scoreAndSort(mergedById.values.toList(), hint);
      if (scoredSoFar.isNotEmpty && scoredSoFar.first.matchScore >= 0.72) {
        break;
      }
    }

    final ranked = _scoreAndSort(mergedById.values.toList(), hint);
    if (ranked.isEmpty) {
      AppLogger.instance.log('LYRICS', '网易云搜索无结果: ${item.name} (queries=$queries)');
      return null;
    }

    // 依次尝试最高匹配度的候选（最多前 3 个），避免最高分恰为纯音乐/无歌词曲目
    final maxTries = math.min(3, ranked.length);
    for (int i = 0; i < maxTries; i++) {
      final best = ranked[i];
      if (best.matchScore < autoMatchMinScore) {
        AppLogger.instance.log(
          'LYRICS',
          '最高候选匹配度低于阈值(${best.matchPercent}% < ${(autoMatchMinScore * 100).round()}%): '
          '${best.name} - ${best.artistText} (id=${best.id})',
        );
        break;
      }
      final saved = await downloadAndSaveForItem(item, best);
      if (saved != null) {
        AppLogger.instance.log(
          'LYRICS',
          '自动下载歌词成功: ${item.name} -> ${best.name} - ${best.artistText} '
          '(id=${best.id}, 匹配度=${best.matchPercent}%)',
        );
        return saved;
      }
    }

    return null;
  }

  /// 手动或自动搜索网易云歌曲候选列表（按与 hint 的匹配度降序）。
  Future<List<NeteaseSongCandidate>> searchCandidates(
    String query, {
    LyricSearchHint? hint,
    int limit = 15,
  }) async {
    final raw = await searchSongs(query, limit: limit);
    if (raw.isEmpty) return const [];
    if (hint == null) return raw;
    return _scoreAndSort(raw, hint);
  }

  /// 调用网易云搜索 API（优先 web 接口，失败时自动兜底旧版 search/get）。
  Future<List<NeteaseSongCandidate>> searchSongs(
    String query, {
    int limit = 10,
  }) async {
    final q = query.trim();
    if (q.isEmpty) return const [];

    final enc = Uri.encodeQueryComponent(q);
    final urls = [
      'https://music.163.com/api/search/get/web?csrf_token=&hlpretag=&hlposttag=&s=$enc&type=1&offset=0&total=true&limit=$limit',
      'https://music.163.com/api/search/get?s=$enc&type=1&offset=0&limit=$limit',
    ];

    for (final url in urls) {
      try {
        final body = await _httpGetJson(url);
        if (body == null) continue;
        final songs = _extractSongsFromResponse(body);
        if (songs.isNotEmpty) {
          AppLogger.instance.log(
            'LYRICS',
            '网易云搜索 "$q" 返回 ${songs.length} 条结果',
          );
          return songs;
        }
      } catch (e) {
        AppLogger.instance.log('LYRICS', '网易云搜索请求异常("$q"): $e');
      }
    }
    return const [];
  }

  List<NeteaseSongCandidate> _extractSongsFromResponse(Map<String, dynamic> body) {
    final result = body['result'];
    if (result is! Map<String, dynamic>) return const [];
    final rawSongs = result['songs'];
    if (rawSongs is! List) return const [];

    final out = <NeteaseSongCandidate>[];
    for (final entry in rawSongs) {
      if (entry is! Map<String, dynamic>) continue;
      final id = (entry['id'] as num?)?.toInt() ?? 0;
      final name = (entry['name'] as String?)?.trim() ?? '';
      if (id <= 0 || name.isEmpty) continue;

      final artists = <String>[];
      final rawArtists = entry['artists'] ?? entry['ar'];
      if (rawArtists is List) {
        for (final a in rawArtists) {
          if (a is Map<String, dynamic>) {
            final an = (a['name'] as String?)?.trim() ?? '';
            if (an.isNotEmpty) artists.add(an);
          }
        }
      }

      String album = '';
      final rawAlbum = entry['album'] ?? entry['al'];
      if (rawAlbum is Map<String, dynamic>) {
        album = (rawAlbum['name'] as String?)?.trim() ?? '';
      }

      final durationMs = (entry['duration'] as num?)?.toInt() ??
          (entry['dt'] as num?)?.toInt() ??
          0;

      out.add(NeteaseSongCandidate(
        id: id,
        name: name,
        artists: artists,
        album: album,
        durationMs: durationMs,
      ));
    }
    return out;
  }

  /// 调用指定网易云歌词 API 下载歌词文本：
  /// `GET https://music.163.com/api/song/lyric?os=pc&id=歌曲ID&lv=-1&tv=-1&kv=-1`
  Future<String?> fetchLyricText(int songId) async {
    final url =
        'https://music.163.com/api/song/lyric?os=pc&id=$songId&lv=-1&tv=-1&kv=-1';
    try {
      final body = await _httpGetJson(url);
      if (body == null) return null;

      String? pickField(String key) {
        final obj = body[key];
        final raw = (obj is Map<String, dynamic>) ? (obj['lyric'] as String?) : null;
        if (raw == null || raw.trim().isEmpty) return null;
        return raw.trim();
      }

      final trimmed = pickField('lrc') ??
          pickField('klyric') ??
          pickField('tlyric') ??
          pickField('romalrc');
      if (trimmed == null) {
        AppLogger.instance.log('LYRICS', '歌曲 id=$songId 无可用 LRC 歌词');
        return null;
      }

      final parsed = LyricsService.parseLrc(trimmed, source: 'netease');
      if (parsed == null || parsed.lines.isEmpty) {
        AppLogger.instance.log('LYRICS', '歌曲 id=$songId 返回内容无法解析为歌词行');
        return null;
      }
      AppLogger.instance.log(
        'LYRICS',
        '歌曲 id=$songId 获取歌词成功: ${parsed.lines.length} 行 (synced=${parsed.isSynced})',
      );
      return trimmed;
    } catch (e) {
      AppLogger.instance.log('LYRICS', '下载歌词异常(id=$songId): $e');
      return null;
    }
  }

  /// 下载指定候选歌曲的歌词并原子写入 App 本地 `.lrc` 文件。
  Future<SavedOnlineLyricMeta?> downloadAndSaveForItem(
    BrowserItem item,
    NeteaseSongCandidate candidate,
  ) async {
    final rawLrc = await fetchLyricText(candidate.id);
    if (rawLrc == null) return null;

    final formatted = _ensureLrcHeaders(
      rawLrc,
      title: candidate.name,
      artist: candidate.artistText,
      album: candidate.album,
    );

    final target = await _lrcFileFor(item.cacheKey);
    final tmp = File('${target.path}.tmp');
    await tmp.writeAsString(formatted, encoding: utf8, flush: true);
    if (await target.exists()) {
      await target.delete();
    }
    await tmp.rename(target.path);

    final parsed = LyricsService.parseLrc(formatted, source: 'netease:lrc');
    if (parsed != null && parsed.lines.isNotEmpty) {
      LyricsService.instance.putCache(item.cacheKey, parsed);
    } else {
      LyricsService.instance.invalidateCache(item.cacheKey);
    }

    final meta = SavedOnlineLyricMeta(
      songId: candidate.id,
      title: candidate.name,
      artist: candidate.artistText,
      album: candidate.album,
      durationMs: candidate.durationMs,
      score: candidate.matchScore,
      savedPath: target.path,
      updatedAtMs: DateTime.now().millisecondsSinceEpoch,
      rawLrc: formatted,
    );

    AppLogger.instance.log(
      'LYRICS',
      'LRC 写盘完成并广播刷新: ${item.name} -> ${target.path} (${formatted.length} 字符, ${parsed?.lines.length ?? 0} 行)',
    );
    // 立即推送事件给播放器 UI，不等待 SQLite KV 落盘
    _savedController.add((cacheKey: item.cacheKey, doc: parsed, meta: meta));

    unawaited(
      AppDatabase.instance
          .setKv(_metaKvKey(item.cacheKey), jsonEncode(meta.toJson()))
          .catchError((Object e) {
        AppLogger.instance.log('LYRICS', '保存网易云歌词元信息到数据库失败(${item.name}): $e');
      }),
    );
    return meta;
  }

  static String _ensureLrcHeaders(
    String raw, {
    required String title,
    required String artist,
    required String album,
  }) {
    final lower = raw.toLowerCase();
    final buf = StringBuffer();
    if (!lower.contains('[ti:') && title.isNotEmpty) {
      buf.writeln('[ti:$title]');
    }
    if (!lower.contains('[ar:') && artist.isNotEmpty) {
      buf.writeln('[ar:$artist]');
    }
    if (!lower.contains('[al:') && album.isNotEmpty) {
      buf.writeln('[al:$album]');
    }
    buf.write(raw);
    return buf.toString();
  }

  /// 对搜索候选列表进行多维度加权匹配评分并降序排列。
  static List<NeteaseSongCandidate> _scoreAndSort(
    List<NeteaseSongCandidate> candidates,
    LyricSearchHint hint,
  ) {
    final scored = candidates
        .map((c) => c.withScore(computeMatchScore(c, hint)))
        .toList();
    scored.sort((a, b) => b.matchScore.compareTo(a.matchScore));
    return scored;
  }

  /// 计算单个候选项与本地线索的加权匹配分数（0.0 ~ 1.0）。
  static double computeMatchScore(
    NeteaseSongCandidate candidate,
    LyricSearchHint hint,
  ) {
    final hasArtist = hint.artist != null && hint.artist!.trim().isNotEmpty;
    final hasAlbum = hint.album != null && hint.album!.trim().isNotEmpty;
    final hasDuration =
        hint.durationMs != null && hint.durationMs! > 0 && candidate.durationMs > 0;

    double wTitle = 0.45;
    double wArtist = hasArtist ? 0.30 : 0.0;
    double wAlbum = hasAlbum ? 0.10 : 0.0;
    double wDuration = hasDuration ? 0.15 : 0.0;

    final weightSum = wTitle + wArtist + wAlbum + wDuration;
    if (weightSum <= 0) return 0.0;
    wTitle /= weightSum;
    wArtist /= weightSum;
    wAlbum /= weightSum;
    wDuration /= weightSum;

    final titleSim = _textSimilarity(hint.title, candidate.name);

    double artistSim = 0.0;
    if (hasArtist) {
      artistSim = _textSimilarity(hint.artist!, candidate.artistText);
      for (final a in candidate.artists) {
        final s = _textSimilarity(hint.artist!, a);
        if (s > artistSim) artistSim = s;
      }
    }

    final albumSim = hasAlbum ? _textSimilarity(hint.album!, candidate.album) : 0.0;

    double durationSim = 0.0;
    if (hasDuration) {
      final diffSec = ((hint.durationMs! - candidate.durationMs).abs()) / 1000.0;
      if (diffSec <= 2.0) {
        durationSim = 1.0;
      } else if (diffSec <= 5.0) {
        durationSim = 0.85;
      } else if (diffSec <= 10.0) {
        durationSim = 0.60;
      } else if (diffSec <= 20.0) {
        durationSim = 0.30;
      } else {
        durationSim = 0.0;
      }
    }

    double score = titleSim * wTitle +
        artistSim * wArtist +
        albumSim * wAlbum +
        durationSim * wDuration;

    // 版本差异惩罚：本地未标注 live/cover/remix/伴奏 时，降低对应变体权重
    final targetHasVer = _reVersionTag.hasMatch(hint.title);
    final candHasVer = _reVersionTag.hasMatch(candidate.name);
    if (!targetHasVer && candHasVer) {
      score -= 0.12;
    }

    return score.clamp(0.0, 1.0);
  }

  static double _textSimilarity(String rawA, String rawB) {
    final a = _normalizeForScore(rawA);
    final b = _normalizeForScore(rawB);
    if (a.isEmpty || b.isEmpty) return 0.0;
    if (a == b) return 1.0;

    final aNoBracket = _normalizeForScore(rawA.replaceAll(_reStripNoise, ' '));
    final bNoBracket = _normalizeForScore(rawB.replaceAll(_reStripNoise, ' '));
    if (aNoBracket.isNotEmpty && aNoBracket == bNoBracket) {
      return 0.94;
    }

    final diceFull = LyricsService.bigramDiceSimilarity(a, b);
    final diceClean = (aNoBracket.isNotEmpty && bNoBracket.isNotEmpty)
        ? LyricsService.bigramDiceSimilarity(aNoBracket, bNoBracket)
        : 0.0;

    double contain = 0.0;
    final shorter = a.length <= b.length ? a : b;
    final longer = a.length <= b.length ? b : a;
    if (shorter.length >= 2 && longer.contains(shorter)) {
      contain = (shorter.length / longer.length).clamp(0.55, 0.90);
    }

    return math.max(math.max(diceFull, diceClean), contain);
  }

  static String _normalizeForScore(String raw) {
    return raw.toLowerCase().replaceAll(_rePunct, '').trim();
  }

  Future<Map<String, dynamic>?> _httpGetJson(String url) async {
    final client = HttpClient()..connectionTimeout = _httpTimeout;
    try {
      final req = await client.getUrl(Uri.parse(url)).timeout(_httpTimeout);
      req.headers.set(HttpHeaders.userAgentHeader, _userAgent);
      req.headers.set(HttpHeaders.refererHeader, 'https://music.163.com/');
      req.headers.set(HttpHeaders.acceptHeader, 'application/json');
      final resp = await req.close().timeout(_httpTimeout);
      if (resp.statusCode != 200) {
        AppLogger.instance.log('LYRICS', '网易云请求失败 HTTP ${resp.statusCode}: $url');
        return null;
      }
      final text = await resp.transform(utf8.decoder).join().timeout(_httpTimeout);
      final decoded = jsonDecode(text);
      return decoded is Map<String, dynamic> ? decoded : null;
    } finally {
      client.close(force: true);
    }
  }
}
