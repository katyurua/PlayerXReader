/// 纯 Dart CUE 分轨表解析器。
/// 支持：
/// - 全局 PERFORMER / TITLE / REM GENRE / REM DATE
/// - 多 FILE 段落（带引号或不带引号文件名）
/// - TRACK nn AUDIO、TITLE、PERFORMER、INDEX 01（MM:SS:FF，每秒 75 帧）
class CueTrack {
  final int trackNumber;
  final String title;
  final String performer;
  final String album;
  final String? genre;
  final String? date;
  final String sourceFileName;
  final int startMs;
  final int? endMs;

  const CueTrack({
    required this.trackNumber,
    required this.title,
    required this.performer,
    required this.album,
    this.genre,
    this.date,
    required this.sourceFileName,
    required this.startMs,
    this.endMs,
  });

  CueTrack copyWith({int? endMs}) => CueTrack(
        trackNumber: trackNumber,
        title: title,
        performer: performer,
        album: album,
        genre: genre,
        date: date,
        sourceFileName: sourceFileName,
        startMs: startMs,
        endMs: endMs ?? this.endMs,
      );

  /// 格式化为 FFmpeg 使用的秒数字符串（精确到毫秒）。
  static String formatSeconds(int ms) {
    final safe = ms < 0 ? 0 : ms;
    final sec = safe ~/ 1000;
    final rem = (safe % 1000).toString().padLeft(3, '0');
    return '$sec.$rem';
  }
}

class CueSheet {
  final String? title;
  final String? performer;
  final String? genre;
  final String? date;
  final List<CueTrack> tracks;

  const CueSheet({
    this.title,
    this.performer,
    this.genre,
    this.date,
    required this.tracks,
  });

  /// 返回去重后的源音频文件名列表（保留出现顺序）。
  List<String> get referencedSourceFiles {
    final seen = <String>{};
    final out = <String>[];
    for (final t in tracks) {
      final k = t.sourceFileName.toLowerCase();
      if (seen.add(k)) out.add(t.sourceFileName);
    }
    return out;
  }
}

class CueParser {
  CueParser._();

  static final RegExp _reQuoted = RegExp(r'^"([^"]*)"');
  static final RegExp _reFile = RegExp(r'^FILE\s+(?:"([^"]+)"|(\S+))\s+\S+', caseSensitive: false);
  static final RegExp _reTrack = RegExp(r'^TRACK\s+(\d+)\s+AUDIO\b', caseSensitive: false);
  static final RegExp _reIndex = RegExp(r'^INDEX\s+(\d+)\s+(\d+):(\d+):(\d+)', caseSensitive: false);
  static final RegExp _reRemDate = RegExp(r'^REM\s+DATE\s+(?:"([^"]*)"|(.+))', caseSensitive: false);
  static final RegExp _reRemGenre = RegExp(r'^REM\s+GENRE\s+(?:"([^"]*)"|(.+))', caseSensitive: false);

  static String _unquote(String raw) {
    final s = raw.trim();
    final m = _reQuoted.firstMatch(s);
    if (m != null) return m.group(1)!.trim();
    if (s.length >= 2 && s.startsWith('"') && s.endsWith('"')) {
      return s.substring(1, s.length - 1).trim();
    }
    return s;
  }

  static int? _parseCueTimeToMs(String mmStr, String ssStr, String ffStr) {
    final mm = int.tryParse(mmStr);
    final ss = int.tryParse(ssStr);
    final ff = int.tryParse(ffStr);
    if (mm == null || ss == null || ff == null) return null;
    final totalSec = mm * 60 + ss;
    final frameMs = (ff * 1000 / 75.0).round();
    return totalSec * 1000 + frameMs;
  }

  /// 解析 CUE 文本为结构化 [CueSheet]。
  static CueSheet parse(String rawText, {String fallbackAlbumTitle = ''}) {
    final text = rawText.replaceAll('\uFEFF', '');
    final lines = text.split(RegExp(r'\r\n|\r|\n'));

    String? globalTitle;
    String? globalPerformer;
    String? globalGenre;
    String? globalDate;
    String currentFile = '';

    int? curTrackNum;
    String? curTrackTitle;
    String? curTrackPerformer;
    int? curIndex01Ms;
    int? curIndex00Ms;

    final rawTracks = <CueTrack>[];

    void flushTrack() {
      if (curTrackNum == null || currentFile.isEmpty) return;
      final start = curIndex01Ms ?? curIndex00Ms;
      if (start == null) return;
      final album = (globalTitle != null && globalTitle!.isNotEmpty)
          ? globalTitle!
          : fallbackAlbumTitle;
      final title = (curTrackTitle != null && curTrackTitle!.isNotEmpty)
          ? curTrackTitle!
          : 'Track ${curTrackNum!.toString().padLeft(2, '0')}';
      final performer = (curTrackPerformer != null && curTrackPerformer!.isNotEmpty)
          ? curTrackPerformer!
          : (globalPerformer ?? '');
      rawTracks.add(CueTrack(
        trackNumber: curTrackNum!,
        title: title,
        performer: performer,
        album: album,
        genre: globalGenre,
        date: globalDate,
        sourceFileName: currentFile,
        startMs: start,
      ));
      curTrackNum = null;
      curTrackTitle = null;
      curTrackPerformer = null;
      curIndex01Ms = null;
      curIndex00Ms = null;
    }

    for (final rawLine in lines) {
      final line = rawLine.trim();
      if (line.isEmpty) continue;
      final upper = line.toUpperCase();

      if (upper.startsWith('FILE ')) {
        flushTrack();
        final m = _reFile.firstMatch(line);
        if (m != null) {
          final fname = (m.group(1) ?? m.group(2) ?? '').trim();
          // 剥离可能的 Windows/Unix 路径前缀，仅保留文件名
          final slash = fname.lastIndexOf(RegExp(r'[/\\]'));
          currentFile = slash >= 0 ? fname.substring(slash + 1) : fname;
        }
        continue;
      }

      if (upper.startsWith('TRACK ')) {
        flushTrack();
        final m = _reTrack.firstMatch(line);
        if (m != null) {
          curTrackNum = int.tryParse(m.group(1)!);
        }
        continue;
      }

      if (upper.startsWith('INDEX ')) {
        final m = _reIndex.firstMatch(line);
        if (m != null) {
          final idx = int.tryParse(m.group(1)!);
          final ms = _parseCueTimeToMs(m.group(2)!, m.group(3)!, m.group(4)!);
          if (ms != null) {
            if (idx == 1) {
              curIndex01Ms = ms;
            } else if (idx == 0) {
              curIndex00Ms = ms;
            }
          }
        }
        continue;
      }

      if (upper.startsWith('TITLE ')) {
        final val = _unquote(line.substring(6));
        if (curTrackNum != null) {
          curTrackTitle = val;
        } else {
          globalTitle = val;
        }
        continue;
      }

      if (upper.startsWith('PERFORMER ')) {
        final val = _unquote(line.substring(10));
        if (curTrackNum != null) {
          curTrackPerformer = val;
        } else {
          globalPerformer = val;
        }
        continue;
      }

      final mDate = _reRemDate.firstMatch(line);
      if (mDate != null && curTrackNum == null) {
        globalDate = (mDate.group(1) ?? mDate.group(2) ?? '').trim();
        continue;
      }

      final mGenre = _reRemGenre.firstMatch(line);
      if (mGenre != null && curTrackNum == null) {
        globalGenre = (mGenre.group(1) ?? mGenre.group(2) ?? '').trim();
        continue;
      }
    }
    flushTrack();

    // 同一 sourceFileName 内相邻音轨推导 endMs
    final finalized = <CueTrack>[];
    for (int i = 0; i < rawTracks.length; i++) {
      final cur = rawTracks[i];
      int? endMs;
      if (i + 1 < rawTracks.length &&
          rawTracks[i + 1].sourceFileName.toLowerCase() ==
              cur.sourceFileName.toLowerCase()) {
        final nextStart = rawTracks[i + 1].startMs;
        if (nextStart > cur.startMs) {
          endMs = nextStart;
        }
      }
      finalized.add(cur.copyWith(endMs: endMs));
    }

    return CueSheet(
      title: globalTitle,
      performer: globalPerformer,
      genre: globalGenre,
      date: globalDate,
      tracks: finalized,
    );
  }
}
