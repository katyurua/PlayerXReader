import 'dart:async';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite/sqflite.dart';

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

/// 统一管理第 3 类「App 普通结构化数据」的 SQLite 数据库：
/// - media_history：视频/音频播放进度、总时长、最近播放时间、音轨与字幕记忆
/// - archive_metadata：ZIP/CBZ 是否为漫画、修改日期校验时间戳
/// - comic_progress：漫画阅读页码记录
/// - app_kv：各类常规设置项与轻量状态键值
class AppDatabase {
  AppDatabase._();
  static final AppDatabase instance = AppDatabase._();

  static const int _dbVersion = 1;
  Database? _db;
  Future<Database>? _opening;

  Future<Database> get database {
    final existing = _db;
    if (existing != null) return Future.value(existing);
    return _opening ??= _open();
  }

  Future<Database> _open() async {
    final dbDir = await getDatabasesPath();
    final dbPath = p.join(dbDir, 'smb_player.db');
    final db = await openDatabase(
      dbPath,
      version: _dbVersion,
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
            updated_at INTEGER NOT NULL DEFAULT 0
          )
        ''');
        await db.execute(
          'CREATE INDEX idx_media_history_last_played ON media_history(last_played_at DESC)',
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
            updated_at INTEGER NOT NULL DEFAULT 0
          )
        ''');
        await db.execute('''
          CREATE TABLE app_kv (
            k TEXT PRIMARY KEY,
            v TEXT NOT NULL
          )
        ''');
      },
    );
    _db = db;
    await _migrateFromSharedPreferencesIfNeeded(db);
    return db;
  }

  Future<void> _migrateFromSharedPreferencesIfNeeded(Database db) async {
    try {
      final rows = await db.query(
        'app_kv',
        where: 'k = ?',
        whereArgs: ['_migrated_prefs_v1'],
        limit: 1,
      );
      if (rows.isNotEmpty) return;

      final prefs = await SharedPreferences.getInstance();
      final keys = prefs.getKeys();
      if (keys.isNotEmpty) {
        final batch = db.batch();
        final mediaMap = <String, Map<String, Object?>>{};

        Map<String, Object?> ensureMedia(String cacheKey) {
          return mediaMap.putIfAbsent(cacheKey, () => {'cache_key': cacheKey});
        }

        for (final k in keys) {
          if (k == 'saved_smb_servers_v1') continue; // 加密数据由 FlutterSecureStorage 管理
          if (k.startsWith('pos_')) {
            final ck = k.substring(4);
            ensureMedia(ck)['position_ms'] = prefs.getInt(k) ?? 0;
          } else if (k.startsWith('dur_')) {
            final ck = k.substring(4);
            ensureMedia(ck)['duration_ms'] = prefs.getInt(k) ?? 0;
          } else if (k.startsWith('last_at_')) {
            final ck = k.substring(8);
            ensureMedia(ck)['last_played_at'] = prefs.getInt(k) ?? 0;
          } else if (k.startsWith('audio_id_')) {
            final ck = k.substring(9);
            ensureMedia(ck)['audio_id'] = prefs.getString(k);
          } else if (k.startsWith('audio_lang_')) {
            final ck = k.substring(11);
            ensureMedia(ck)['audio_lang'] = prefs.getString(k);
          } else if (k.startsWith('audio_title_')) {
            final ck = k.substring(12);
            ensureMedia(ck)['audio_title'] = prefs.getString(k);
          } else if (k.startsWith('sub_id_')) {
            final ck = k.substring(7);
            ensureMedia(ck)['sub_id'] = prefs.getString(k);
          } else if (k.startsWith('sub_lang_')) {
            final ck = k.substring(9);
            ensureMedia(ck)['sub_lang'] = prefs.getString(k);
          } else if (k.startsWith('sub_title_')) {
            final ck = k.substring(10);
            ensureMedia(ck)['sub_title'] = prefs.getString(k);
          } else if (k.startsWith('comic_page_')) {
            final ck = k.substring(11);
            final page = prefs.getInt(k) ?? 0;
            batch.insert(
              'comic_progress',
              {
                'cache_key': ck,
                'last_page': page,
                'updated_at': DateTime.now().millisecondsSinceEpoch,
              },
              conflictAlgorithm: ConflictAlgorithm.ignore,
            );
          } else {
            final val = prefs.get(k);
            if (val != null) {
              batch.insert(
                'app_kv',
                {'k': k, 'v': val.toString()},
                conflictAlgorithm: ConflictAlgorithm.ignore,
              );
            }
          }
        }

        final now = DateTime.now().millisecondsSinceEpoch;
        for (final entry in mediaMap.values) {
          entry['updated_at'] = now;
          batch.insert(
            'media_history',
            entry,
            conflictAlgorithm: ConflictAlgorithm.ignore,
          );
        }
        batch.insert(
          'app_kv',
          {'k': '_migrated_prefs_v1', 'v': '1'},
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
        await batch.commit(noResult: true);
      } else {
        await db.insert(
          'app_kv',
          {'k': '_migrated_prefs_v1', 'v': '1'},
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
      }
    } catch (_) {}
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

  // ---- Comic Progress ----

  Future<int> getComicPage(String cacheKey) async {
    final db = await database;
    final rows = await db.query(
      'comic_progress',
      columns: ['last_page'],
      where: 'cache_key = ?',
      whereArgs: [cacheKey],
      limit: 1,
    );
    if (rows.isEmpty) return 0;
    return (rows.first['last_page'] as num?)?.toInt() ?? 0;
  }

  Future<void> saveComicPage(String cacheKey, int page) async {
    final db = await database;
    await db.insert(
      'comic_progress',
      {
        'cache_key': cacheKey,
        'last_page': page,
        'updated_at': DateTime.now().millisecondsSinceEpoch,
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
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
    // SQLite max host parameters is 999; query in chunks of 200.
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
}
