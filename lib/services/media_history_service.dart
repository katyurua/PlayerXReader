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

class RecentPlayRecord {
  final String cacheKey;
  final int positionMs;
  final int durationMs;
  final int lastPlayedAt;
  final String itemName;
  final String sourceType;
  final String? smbServerId;
  final String? smbShare;
  final String itemPath;
  final int fileSize;

  const RecentPlayRecord({
    required this.cacheKey,
    required this.positionMs,
    required this.durationMs,
    required this.lastPlayedAt,
    required this.itemName,
    required this.sourceType,
    this.smbServerId,
    this.smbShare,
    required this.itemPath,
    required this.fileSize,
  });
}

class MediaHistoryService {
  MediaHistoryService._();
  static final MediaHistoryService instance = MediaHistoryService._();

  Future<void> deleteProgress(String cacheKey) async {
    final db = await AppDatabase.instance.database;
    await db.delete(
      'media_history',
      where: 'cache_key = ?',
      whereArgs: [cacheKey],
    );
  }

  Future<void> deleteProgressBatch(List<String> cacheKeys) async {
    if (cacheKeys.isEmpty) return;
    final db = await AppDatabase.instance.database;
    final batch = db.batch();
    for (final k in cacheKeys) {
      batch.delete('media_history', where: 'cache_key = ?', whereArgs: [k]);
    }
    await batch.commit(noResult: true);
  }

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

  Future<void> savePosition(
    String cacheKey,
    int positionMs, {
    String? itemName,
    String? sourceType,
    String? smbServerId,
    String? smbShare,
    String? itemPath,
    int? fileSize,
  }) async {
    final db = await AppDatabase.instance.database;
    final now = DateTime.now().millisecondsSinceEpoch;
    final updated = await db.rawUpdate(
      '''
      UPDATE media_history SET
        position_ms = ?,
        last_played_at = ?,
        updated_at = ?,
        item_name = COALESCE(?, item_name),
        source_type = COALESCE(?, source_type),
        smb_server_id = COALESCE(?, smb_server_id),
        smb_share = COALESCE(?, smb_share),
        item_path = COALESCE(?, item_path),
        file_size = CASE WHEN ? > 0 THEN ? ELSE file_size END
      WHERE cache_key = ?
      ''',
      [
        positionMs,
        now,
        now,
        itemName,
        sourceType,
        smbServerId,
        smbShare,
        itemPath,
        fileSize ?? 0,
        fileSize ?? 0,
        cacheKey,
      ],
    );
    if (updated == 0) {
      await db.insert(
        'media_history',
        {
          'cache_key': cacheKey,
          'position_ms': positionMs,
          'last_played_at': now,
          'updated_at': now,
          'item_name': itemName,
          'source_type': sourceType,
          'smb_server_id': smbServerId,
          'smb_share': smbShare,
          'item_path': itemPath,
          'file_size': fileSize ?? 0,
        },
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    }
  }

  /// 查询当前目录下最近播放的一个媒体 key（保留原有功能，不与全局文件夹高亮冲突）。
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

  /// 查询全局最近播放的 1 条视频/音频记录（用于文件夹全路径高亮）。
  Future<RecentPlayRecord?> getGlobalLatestPlayed() async {
    final list = await getRecentPlayedList(limit: 1);
    return list.isEmpty ? null : list.first;
  }

  /// 查询最近播放列表（按播放时间倒序）。
  Future<List<RecentPlayRecord>> getRecentPlayedList({int limit = 100}) async {
    final db = await AppDatabase.instance.database;
    final rows = await db.query(
      'media_history',
      where: 'last_played_at > 0 AND item_path IS NOT NULL',
      orderBy: 'last_played_at DESC',
      limit: limit,
    );
    return rows
        .map(
          (r) => RecentPlayRecord(
            cacheKey: r['cache_key'] as String,
            positionMs: (r['position_ms'] as num?)?.toInt() ?? 0,
            durationMs: (r['duration_ms'] as num?)?.toInt() ?? 0,
            lastPlayedAt: (r['last_played_at'] as num?)?.toInt() ?? 0,
            itemName: r['item_name'] as String? ?? '',
            sourceType: r['source_type'] as String? ?? 'local',
            smbServerId: r['smb_server_id'] as String?,
            smbShare: r['smb_share'] as String?,
            itemPath: r['item_path'] as String? ?? '',
            fileSize: (r['file_size'] as num?)?.toInt() ?? 0,
          ),
        )
        .toList();
  }

  /// 删除指定的一个或多个播放记录。
  Future<void> deleteHistoryRecords(List<String> cacheKeys) async {
    if (cacheKeys.isEmpty) return;
    final db = await AppDatabase.instance.database;
    final batch = db.batch();
    for (final k in cacheKeys) {
      batch.delete('media_history', where: 'cache_key = ?', whereArgs: [k]);
    }
    await batch.commit(noResult: true);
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
