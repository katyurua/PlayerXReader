import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';

class AudioLoudnessRecord {
  final String cacheKey;
  final String fingerprint;
  final String albumKey;
  final double integratedLufs;
  final double truePeakDbtp;
  final double lra;
  final int scannedAtMs;

  const AudioLoudnessRecord({
    required this.cacheKey,
    required this.fingerprint,
    required this.albumKey,
    required this.integratedLufs,
    required this.truePeakDbtp,
    required this.lra,
    required this.scannedAtMs,
  });
}

class ArchiveMetaRecord {
  final String cacheKey;
  final bool isComic;
  final int sourceModifiedMs;
  final int cachedAtMs;

  const ArchiveMetaRecord({
    required this.cacheKey,
    required this.isComic,
    required this.sourceModifiedMs,
    required this.cachedAtMs,
  });
}

class RecentVisitRecord {
  final String visitKey;
  final String title;
  final String sourceType;
  final String? smbServerId;
  final String? smbShare;
  final String dirPath;
  final int visitedAt;

  const RecentVisitRecord({
    required this.visitKey,
    required this.title,
    required this.sourceType,
    this.smbServerId,
    this.smbShare,
    required this.dirPath,
    required this.visitedAt,
  });
}

class QuickAccessRecord {
  final String accessKey;
  final String title;
  final String sourceType;
  final String? smbServerId;
  final String? smbShare;
  final String dirPath;
  final int addedAt;

  const QuickAccessRecord({
    required this.accessKey,
    required this.title,
    required this.sourceType,
    this.smbServerId,
    this.smbShare,
    required this.dirPath,
    required this.addedAt,
  });
}

/// 统一管理第 3 类「App 普通结构化数据」的 SQLite 数据库：
/// - media_history：视频/音频播放进度、总时长、最近播放时间、音轨与字幕记忆及文件路径元数据
/// - recent_visits：最近访问过的本地与 SMB 目录路径
/// - archive_metadata：ZIP/CBZ 是否为漫画、修改日期校验时间戳
/// - comic_progress：漫画阅读页码记录
/// - app_kv：各类常规设置项与轻量状态键值
class AppDatabase {
  AppDatabase._();
  static final AppDatabase instance = AppDatabase._();

  static const int _dbVersion = 5;
  Database? _db;
  Future<Database>? _opening;
  final ValueNotifier<int> quickAccessVersion = ValueNotifier<int>(0);

  Future<Database> get database {
    final existing = _db;
    if (existing != null) return Future.value(existing);
    final pending = _opening;
    if (pending != null) return pending;
    final future = _open().catchError((Object e, StackTrace st) {
      _opening = null;
      Error.throwWithStackTrace(e, st);
    });
    _opening = future;
    return future;
  }

  Future<Database> _open() async {
    final dbDir = await getDatabasesPath();
    final dbPath = p.join(dbDir, 'smb_player.db');
    final db = await openDatabase(
      dbPath,
      version: _dbVersion,
      onConfigure: (db) async {
        try {
          await db.rawQuery('PRAGMA journal_mode = WAL');
          await db.rawQuery('PRAGMA synchronous = NORMAL');
        } catch (e) {
          debugPrint('[APP_DATABASE] 捕获异常(L118): $e');
        }
      },
      onCreate: (db, version) async {
        await db.execute('''
          CREATE TABLE media_history (
            cache_key TEXT PRIMARY KEY,
            position_ms INTEGER NOT NULL DEFAULT 0,
            duration_ms INTEGER NOT NULL DEFAULT 0,
            last_played_at INTEGER NOT NULL DEFAULT 0,
            audio_id TEXT,
            audio_lang TEXT,
            audio_title TEXT,
            sub_id TEXT,
            sub_lang TEXT,
            sub_title TEXT,
            updated_at INTEGER NOT NULL DEFAULT 0,
            item_name TEXT,
            source_type TEXT,
            smb_server_id TEXT,
            smb_share TEXT,
            item_path TEXT,
            file_size INTEGER NOT NULL DEFAULT 0
          )
        ''');
        await db.execute(
          'CREATE INDEX idx_media_history_last_played ON media_history(last_played_at DESC)',
        );
        await db.execute('''
          CREATE TABLE recent_visits (
            visit_key TEXT PRIMARY KEY,
            title TEXT NOT NULL,
            source_type TEXT NOT NULL,
            smb_server_id TEXT,
            smb_share TEXT,
            dir_path TEXT NOT NULL,
            visited_at INTEGER NOT NULL DEFAULT 0
          )
        ''');
        await db.execute(
          'CREATE INDEX idx_recent_visits_at ON recent_visits(visited_at DESC)',
        );
        await db.execute('''
          CREATE TABLE archive_metadata (
            cache_key TEXT PRIMARY KEY,
            is_comic INTEGER NOT NULL DEFAULT 1,
            source_modified_ms INTEGER NOT NULL DEFAULT -1,
            cached_at_ms INTEGER NOT NULL DEFAULT 0
          )
        ''');
        await db.execute('''
          CREATE TABLE comic_progress (
            cache_key TEXT PRIMARY KEY,
            last_page INTEGER NOT NULL DEFAULT 0,
            total_pages INTEGER NOT NULL DEFAULT 0,
            updated_at INTEGER NOT NULL DEFAULT 0
          )
        ''');
        await db.execute('''
          CREATE TABLE app_kv (
            k TEXT PRIMARY KEY,
            v TEXT NOT NULL
          )
        ''');
        await db.execute('''
          CREATE TABLE audio_loudness (
            cache_key TEXT PRIMARY KEY,
            fingerprint TEXT NOT NULL,
            album_key TEXT NOT NULL,
            integrated_lufs REAL NOT NULL,
            true_peak_dbtp REAL NOT NULL DEFAULT 0.0,
            lra REAL NOT NULL DEFAULT 0.0,
            scanned_at_ms INTEGER NOT NULL DEFAULT 0
          )
        ''');
        await db.execute(
          'CREATE INDEX idx_audio_loudness_album ON audio_loudness(album_key)',
        );
        await db.execute('''
          CREATE TABLE quick_access (
            access_key TEXT PRIMARY KEY,
            title TEXT NOT NULL,
            source_type TEXT NOT NULL,
            smb_server_id TEXT,
            smb_share TEXT,
            dir_path TEXT NOT NULL,
            added_at INTEGER NOT NULL DEFAULT 0
          )
        ''');
        await db.execute(
          'CREATE INDEX idx_quick_access_at ON quick_access(added_at DESC)',
        );
      },
      onUpgrade: (db, oldVersion, newVersion) async {
        if (oldVersion < 2) {
          for (final col in [
            'ALTER TABLE media_history ADD COLUMN item_name TEXT',
            'ALTER TABLE media_history ADD COLUMN source_type TEXT',
            'ALTER TABLE media_history ADD COLUMN smb_server_id TEXT',
            'ALTER TABLE media_history ADD COLUMN smb_share TEXT',
            'ALTER TABLE media_history ADD COLUMN item_path TEXT',
            'ALTER TABLE media_history ADD COLUMN file_size INTEGER NOT NULL DEFAULT 0',
          ]) {
            try {
              await db.execute(col);
            } catch (e) {
              debugPrint('[APP_DATABASE] 捕获异常(L222): $e');
            }
          }
          await db.execute('''
            CREATE TABLE IF NOT EXISTS recent_visits (
              visit_key TEXT PRIMARY KEY,
              title TEXT NOT NULL,
              source_type TEXT NOT NULL,
              smb_server_id TEXT,
              smb_share TEXT,
              dir_path TEXT NOT NULL,
              visited_at INTEGER NOT NULL DEFAULT 0
            )
          ''');
          await db.execute(
            'CREATE INDEX IF NOT EXISTS idx_recent_visits_at ON recent_visits(visited_at DESC)',
          );
        }
        if (oldVersion < 3) {
          try {
            await db.execute(
              'ALTER TABLE comic_progress ADD COLUMN total_pages INTEGER NOT NULL DEFAULT 0',
            );
          } catch (e) {
            debugPrint('[APP_DATABASE] 捕获异常(L244): $e');
          }
        }
        if (oldVersion < 4) {
          await db.execute('''
            CREATE TABLE IF NOT EXISTS audio_loudness (
              cache_key TEXT PRIMARY KEY,
              fingerprint TEXT NOT NULL,
              album_key TEXT NOT NULL,
              integrated_lufs REAL NOT NULL,
              true_peak_dbtp REAL NOT NULL DEFAULT 0.0,
              lra REAL NOT NULL DEFAULT 0.0,
              scanned_at_ms INTEGER NOT NULL DEFAULT 0
            )
          ''');
          await db.execute(
            'CREATE INDEX IF NOT EXISTS idx_audio_loudness_album ON audio_loudness(album_key)',
          );
        }
        if (oldVersion < 5) {
          await db.execute('''
            CREATE TABLE IF NOT EXISTS quick_access (
              access_key TEXT PRIMARY KEY,
              title TEXT NOT NULL,
              source_type TEXT NOT NULL,
              smb_server_id TEXT,
              smb_share TEXT,
              dir_path TEXT NOT NULL,
              added_at INTEGER NOT NULL DEFAULT 0
            )
          ''');
          await db.execute(
            'CREATE INDEX IF NOT EXISTS idx_quick_access_at ON quick_access(added_at DESC)',
          );
        }
      },
    );
    _db = db;
    return db;
  }

  // ---- Generic KV (settings & lightweight app state) ----

  Future<String?> getKv(String key) async {
    final db = await database;
    final rows = await db.query(
      'app_kv',
      columns: ['v'],
      where: 'k = ?',
      whereArgs: [key],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    return rows.first['v'] as String?;
  }

  Future<void> setKv(String key, String value) async {
    final db = await database;
    await db.insert(
      'app_kv',
      {'k': key, 'v': value},
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  Future<void> removeKv(String key) async {
    final db = await database;
    await db.delete('app_kv', where: 'k = ?', whereArgs: [key]);
  }

  // ---- Recent Visits ----

  Future<void> recordRecentVisit(RecentVisitRecord record) async {
    final db = await database;
    await db.insert(
      'recent_visits',
      {
        'visit_key': record.visitKey,
        'title': record.title,
        'source_type': record.sourceType,
        'smb_server_id': record.smbServerId,
        'smb_share': record.smbShare,
        'dir_path': record.dirPath,
        'visited_at': record.visitedAt,
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  Future<List<RecentVisitRecord>> getRecentVisits({int limit = 100}) async {
    final db = await database;
    final rows = await db.query(
      'recent_visits',
      orderBy: 'visited_at DESC',
      limit: limit,
    );
    return rows
        .map(
          (r) => RecentVisitRecord(
            visitKey: r['visit_key'] as String,
            title: r['title'] as String? ?? '',
            sourceType: r['source_type'] as String? ?? 'local',
            smbServerId: r['smb_server_id'] as String?,
            smbShare: r['smb_share'] as String?,
            dirPath: r['dir_path'] as String? ?? '',
            visitedAt: (r['visited_at'] as num?)?.toInt() ?? 0,
          ),
        )
        .toList();
  }

  Future<void> deleteRecentVisits(List<String> visitKeys) async {
    if (visitKeys.isEmpty) return;
    final db = await database;
    final batch = db.batch();
    for (final k in visitKeys) {
      batch.delete('recent_visits', where: 'visit_key = ?', whereArgs: [k]);
    }
    await batch.commit(noResult: true);
  }

  // ---- Comic Progress ----

  Future<({int lastPage, int totalPages})?> getComicProgress(
      String cacheKey) async {
    final db = await database;
    final rows = await db.query(
      'comic_progress',
      columns: ['last_page', 'total_pages'],
      where: 'cache_key = ?',
      whereArgs: [cacheKey],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    final r = rows.first;
    return (
      lastPage: (r['last_page'] as num?)?.toInt() ?? 0,
      totalPages: (r['total_pages'] as num?)?.toInt() ?? 0,
    );
  }

  Future<int> getComicPage(String cacheKey) async {
    final p = await getComicProgress(cacheKey);
    return p?.lastPage ?? 0;
  }

  Future<void> saveComicPage(
    String cacheKey,
    int page, {
    int totalPages = 0,
  }) async {
    final db = await database;
    await db.insert(
      'comic_progress',
      {
        'cache_key': cacheKey,
        'last_page': page,
        'total_pages': totalPages,
        'updated_at': DateTime.now().millisecondsSinceEpoch,
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  Future<void> deleteComicProgress(String cacheKey) async {
    final db = await database;
    await db.delete(
      'comic_progress',
      where: 'cache_key = ?',
      whereArgs: [cacheKey],
    );
  }

  Future<void> deleteComicProgressBatch(List<String> cacheKeys) async {
    if (cacheKeys.isEmpty) return;
    final db = await database;
    final batch = db.batch();
    for (final k in cacheKeys) {
      batch.delete('comic_progress', where: 'cache_key = ?', whereArgs: [k]);
    }
    await batch.commit(noResult: true);
  }

  Future<void> clearAllHistory() async {
    final db = await database;
    await db.delete('media_history');
    await db.delete('comic_progress');
    await db.delete('recent_visits');
  }

  // ---- Archive Metadata (non-comic detection & modified date validation) ----

  Future<ArchiveMetaRecord?> getArchiveMeta(String cacheKey) async {
    final db = await database;
    final rows = await db.query(
      'archive_metadata',
      where: 'cache_key = ?',
      whereArgs: [cacheKey],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    final r = rows.first;
    return ArchiveMetaRecord(
      cacheKey: r['cache_key'] as String,
      isComic: ((r['is_comic'] as num?)?.toInt() ?? 1) != 0,
      sourceModifiedMs: (r['source_modified_ms'] as num?)?.toInt() ?? -1,
      cachedAtMs: (r['cached_at_ms'] as num?)?.toInt() ?? 0,
    );
  }

  Future<Map<String, ArchiveMetaRecord>> getArchiveMetaBatch(
    List<String> cacheKeys,
  ) async {
    if (cacheKeys.isEmpty) return {};
    final db = await database;
    final result = <String, ArchiveMetaRecord>{};
    for (int i = 0; i < cacheKeys.length; i += 200) {
      final chunk = cacheKeys.sublist(i, (i + 200).clamp(0, cacheKeys.length));
      final placeholders = List.filled(chunk.length, '?').join(',');
      final rows = await db.rawQuery(
        'SELECT cache_key, is_comic, source_modified_ms, cached_at_ms '
        'FROM archive_metadata WHERE cache_key IN ($placeholders)',
        chunk,
      );
      for (final r in rows) {
        final ck = r['cache_key'] as String;
        result[ck] = ArchiveMetaRecord(
          cacheKey: ck,
          isComic: ((r['is_comic'] as num?)?.toInt() ?? 1) != 0,
          sourceModifiedMs: (r['source_modified_ms'] as num?)?.toInt() ?? -1,
          cachedAtMs: (r['cached_at_ms'] as num?)?.toInt() ?? 0,
        );
      }
    }
    return result;
  }

  Future<void> upsertArchiveMeta(ArchiveMetaRecord record) async {
    final db = await database;
    await db.insert(
      'archive_metadata',
      {
        'cache_key': record.cacheKey,
        'is_comic': record.isComic ? 1 : 0,
        'source_modified_ms': record.sourceModifiedMs,
        'cached_at_ms': record.cachedAtMs,
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  // ---- Audio Loudness (App-local ReplayGain / EBU R128 cache) ----

  AudioLoudnessRecord _audioLoudnessFromRow(Map<String, Object?> r) {
    return AudioLoudnessRecord(
      cacheKey: r['cache_key'] as String,
      fingerprint: r['fingerprint'] as String? ?? '',
      albumKey: r['album_key'] as String? ?? '',
      integratedLufs: (r['integrated_lufs'] as num?)?.toDouble() ?? -18.0,
      truePeakDbtp: (r['true_peak_dbtp'] as num?)?.toDouble() ?? 0.0,
      lra: (r['lra'] as num?)?.toDouble() ?? 0.0,
      scannedAtMs: (r['scanned_at_ms'] as num?)?.toInt() ?? 0,
    );
  }

  Future<AudioLoudnessRecord?> getAudioLoudness(String cacheKey) async {
    final db = await database;
    final rows = await db.query(
      'audio_loudness',
      where: 'cache_key = ?',
      whereArgs: [cacheKey],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    return _audioLoudnessFromRow(rows.first);
  }

  Future<List<AudioLoudnessRecord>> getAudioLoudnessByAlbum(
    String albumKey,
  ) async {
    final db = await database;
    final rows = await db.query(
      'audio_loudness',
      where: 'album_key = ?',
      whereArgs: [albumKey],
    );
    return rows.map(_audioLoudnessFromRow).toList();
  }

  Future<void> upsertAudioLoudness(AudioLoudnessRecord record) async {
    final db = await database;
    await db.insert(
      'audio_loudness',
      {
        'cache_key': record.cacheKey,
        'fingerprint': record.fingerprint,
        'album_key': record.albumKey,
        'integrated_lufs': record.integratedLufs,
        'true_peak_dbtp': record.truePeakDbtp,
        'lra': record.lra,
        'scanned_at_ms': record.scannedAtMs,
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  Future<void> deleteAudioLoudness(String cacheKey) async {
    final db = await database;
    await db.delete(
      'audio_loudness',
      where: 'cache_key = ?',
      whereArgs: [cacheKey],
    );
  }

  Future<void> clearAudioLoudness() async {
    final db = await database;
    await db.delete('audio_loudness');
  }

  // ---- Quick Access (pinned directories on Network Storage home) ----

  Future<void> addQuickAccess(QuickAccessRecord record) async {
    final db = await database;
    await db.insert(
      'quick_access',
      {
        'access_key': record.accessKey,
        'title': record.title,
        'source_type': record.sourceType,
        'smb_server_id': record.smbServerId,
        'smb_share': record.smbShare,
        'dir_path': record.dirPath,
        'added_at': record.addedAt,
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    quickAccessVersion.value++;
  }

  Future<List<QuickAccessRecord>> getQuickAccessItems() async {
    final db = await database;
    final rows = await db.query(
      'quick_access',
      orderBy: 'added_at DESC',
    );
    return rows
        .map(
          (r) => QuickAccessRecord(
            accessKey: r['access_key'] as String,
            title: r['title'] as String? ?? '',
            sourceType: r['source_type'] as String? ?? 'local',
            smbServerId: r['smb_server_id'] as String?,
            smbShare: r['smb_share'] as String?,
            dirPath: r['dir_path'] as String? ?? '',
            addedAt: (r['added_at'] as num?)?.toInt() ?? 0,
          ),
        )
        .toList();
  }

  Future<bool> hasQuickAccess(String accessKey) async {
    final db = await database;
    final rows = await db.query(
      'quick_access',
      columns: ['access_key'],
      where: 'access_key = ?',
      whereArgs: [accessKey],
      limit: 1,
    );
    return rows.isNotEmpty;
  }

  Future<void> deleteQuickAccess(String accessKey) async {
    final db = await database;
    await db.delete(
      'quick_access',
      where: 'access_key = ?',
      whereArgs: [accessKey],
    );
    quickAccessVersion.value++;
  }
}
