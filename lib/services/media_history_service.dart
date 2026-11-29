import 'package:sqflite/sqflite.dart';
import 'app_database.dart';

class MediaProgress {
  final int positionMs;
  final int durationMs;

  const MediaProgress({required this.positionMs, required this.durationMs});

  String get displayText {
    if (durationMs <= 0) return '--:--';
    final posStr = formatMs(positionMs);
    final durStr = formatMs(durationMs);
    return '$posStr / $durStr';
  }

  static String formatMs(int ms) {
    if (ms <= 0) return '0:00';
    final d = Duration(milliseconds: ms);
    final h = d.inHours;
    final m = d.inMinutes.remainder(60);
    final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
    if (h > 0) {
      return '$h:${m.toString().padLeft(2, '0')}:$s';
    }
    return '$m:$s';
  }
}

class SavedTrackSelection {
  final String id;
  final String? language;
  final String? title;

  const SavedTrackSelection({
    required this.id,
    this.language,
    this.title,
  });
}

class MediaHistoryService {
  MediaHistoryService._();
  static final MediaHistoryService instance = MediaHistoryService._();

  Future<MediaProgress> getProgress(String cacheKey) async {
    final db = await AppDatabase.instance.database;
    final rows = await db.query(
      'media_history',
      columns: ['position_ms', 'duration_ms'],
      where: 'cache_key = ?',
      whereArgs: [cacheKey],
      limit: 1,
    );
    if (rows.isEmpty) {
      return const MediaProgress(positionMs: 0, durationMs: 0);
    }
    final r = rows.first;
    return MediaProgress(
      positionMs: (r['position_ms'] as num?)?.toInt() ?? 0,
      durationMs: (r['duration_ms'] as num?)?.toInt() ?? 0,
    );
  }

  Future<void> savePosition(String cacheKey, int positionMs) async {
    final db = await AppDatabase.instance.database;
    final now = DateTime.now().millisecondsSinceEpoch;
    final updated = await db.rawUpdate(
      'UPDATE media_history SET position_ms = ?, last_played_at = ?, updated_at = ? WHERE cache_key = ?',
      [positionMs, now, now, cacheKey],
    );
    if (updated == 0) {
      await db.insert(
        'media_history',
        {
          'cache_key': cacheKey,
          'position_ms': positionMs,
          'last_played_at': now,
          'updated_at': now,
        },
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    }
  }

  Future<String?> getLatestPlayedKey(Iterable<String> cacheKeys) async {
    final keys = cacheKeys.toList();
    if (keys.isEmpty) return null;
    final db = await AppDatabase.instance.database;
    String? latestKey;
    int latestTs = 0;
    for (int i = 0; i < keys.length; i += 200) {
      final chunk = keys.sublist(i, (i + 200).clamp(0, keys.length));
      final placeholders = List.filled(chunk.length, '?').join(',');
      final rows = await db.rawQuery(
        'SELECT cache_key, last_played_at FROM media_history '
        'WHERE cache_key IN ($placeholders) AND last_played_at > 0 '
        'ORDER BY last_played_at DESC LIMIT 1',
        chunk,
      );
      if (rows.isNotEmpty) {
        final ts = (rows.first['last_played_at'] as num?)?.toInt() ?? 0;
        if (ts > latestTs) {
          latestTs = ts;
          latestKey = rows.first['cache_key'] as String?;
        }
      }
    }
    return latestKey;
  }

  Future<void> saveDuration(String cacheKey, int durationMs) async {
    if (durationMs <= 0) return;
    final db = await AppDatabase.instance.database;
    final now = DateTime.now().millisecondsSinceEpoch;
    final updated = await db.rawUpdate(
      'UPDATE media_history SET duration_ms = ?, updated_at = ? WHERE cache_key = ?',
      [durationMs, now, cacheKey],
    );
    if (updated == 0) {
      await db.insert(
        'media_history',
        {
          'cache_key': cacheKey,
          'duration_ms': durationMs,
          'updated_at': now,
        },
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    }
  }

  Future<void> saveAudioTrack(
    String cacheKey, {
    required String id,
    String? language,
    String? title,
  }) async {
    final db = await AppDatabase.instance.database;
    final now = DateTime.now().millisecondsSinceEpoch;
    final updated = await db.rawUpdate(
      'UPDATE media_history SET audio_id = ?, audio_lang = ?, audio_title = ?, updated_at = ? WHERE cache_key = ?',
      [id, language, title, now, cacheKey],
    );
    if (updated == 0) {
      await db.insert(
        'media_history',
        {
          'cache_key': cacheKey,
          'audio_id': id,
          'audio_lang': language,
          'audio_title': title,
          'updated_at': now,
        },
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    }
  }

  Future<void> saveSubtitleTrack(
    String cacheKey, {
    required String id,
    String? language,
    String? title,
  }) async {
    final db = await AppDatabase.instance.database;
    final now = DateTime.now().millisecondsSinceEpoch;
    final updated = await db.rawUpdate(
      'UPDATE media_history SET sub_id = ?, sub_lang = ?, sub_title = ?, updated_at = ? WHERE cache_key = ?',
      [id, language, title, now, cacheKey],
    );
    if (updated == 0) {
      await db.insert(
        'media_history',
        {
          'cache_key': cacheKey,
          'sub_id': id,
          'sub_lang': language,
          'sub_title': title,
          'updated_at': now,
        },
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    }
  }

  Future<SavedTrackSelection?> getAudioTrack(String cacheKey) async {
    final db = await AppDatabase.instance.database;
    final rows = await db.query(
      'media_history',
      columns: ['audio_id', 'audio_lang', 'audio_title'],
      where: 'cache_key = ?',
      whereArgs: [cacheKey],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    final id = rows.first['audio_id'] as String?;
    if (id == null || id.isEmpty) return null;
    return SavedTrackSelection(
      id: id,
      language: rows.first['audio_lang'] as String?,
      title: rows.first['audio_title'] as String?,
    );
  }

  Future<SavedTrackSelection?> getSubtitleTrack(String cacheKey) async {
    final db = await AppDatabase.instance.database;
    final rows = await db.query(
      'media_history',
      columns: ['sub_id', 'sub_lang', 'sub_title'],
      where: 'cache_key = ?',
      whereArgs: [cacheKey],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    final id = rows.first['sub_id'] as String?;
    if (id == null || id.isEmpty) return null;
    return SavedTrackSelection(
      id: id,
      language: rows.first['sub_lang'] as String?,
      title: rows.first['sub_title'] as String?,
    );
  }
}
