import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../models/browser_item.dart';
import '../utils/cache_key_utils.dart';
import 'streaming_zip_reader.dart';

/// 独立的漫画首页 ZIP 索引与压缩包指纹记录（仅存首页元数据，~180B）。
class ComicCoverIndexEntry {
  final String fingerprint;
  final bool isComic;
  final ZipImageEntry? firstEntry;
  final int updatedAtMs;

  const ComicCoverIndexEntry({
    required this.fingerprint,
    required this.isComic,
    this.firstEntry,
    required this.updatedAtMs,
  });

  Map<String, dynamic> toJson() => {
        'fp': fingerprint,
        'isComic': isComic,
        'updatedAtMs': updatedAtMs,
        if (firstEntry != null) 'entry': firstEntry!.toJson(),
      };

  factory ComicCoverIndexEntry.fromJson(Map<String, dynamic> json) {
    final rawEntry = json['entry'];
    return ComicCoverIndexEntry(
      fingerprint: json['fp'] as String? ?? '',
      isComic: json['isComic'] as bool? ?? false,
      firstEntry: rawEntry is Map<String, dynamic>
          ? ZipImageEntry.fromJson(rawEntry)
          : null,
      updatedAtMs: (json['updatedAtMs'] as num?)?.toInt() ?? 0,
    );
  }
}

/// 低耦合漫画首页索引与指纹缓存存储：
/// 1) 单独缓存首页 ZIP 成员索引，避免每次打开或解析整个中央目录；
/// 2) 提供零 I/O 指纹计算与校验，让文件浏览器直接命中已缓存的首页缩略图。
class ComicCoverIndexStore {
  ComicCoverIndexStore._();

  static final ComicCoverIndexStore instance = ComicCoverIndexStore._();

  static const String _folderName = 'comic_cover_index';
  final Map<String, ComicCoverIndexEntry> _memCache = {};
  Directory? _cacheDir;

  /// 根据已知文件元数据生成压缩包指纹（零网络、零 ZIP I/O）。
  static String fingerprintOf(BrowserItem item) {
    final modMs = item.modified?.millisecondsSinceEpoch ?? 0;
    return '${item.size}|$modMs|${item.sourceType.name}|${item.smbServerId ?? ''}|${item.path}';
  }

  Future<Directory> _ensureDir() async {
    if (_cacheDir != null) return _cacheDir!;
    final root = await getTemporaryDirectory();
    final dir = Directory(p.join(root.path, _folderName));
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    _cacheDir = dir;
    return dir;
  }

  Future<File> _indexFileFor(String cacheKey) async {
    final dir = await _ensureDir();
    final safe = CacheKeyUtils.safeFileStem(cacheKey);
    return File(p.join(dir.path, '${safe}_cover_idx.json'));
  }

  /// 读取首页索引并校验压缩包指纹；若指纹不匹配则返回 null（并自动忽略旧记录）。
  Future<ComicCoverIndexEntry?> getValid(BrowserItem item) async {
    final key = item.cacheKey;
    final fp = fingerprintOf(item);
    final mem = _memCache[key];
    if (mem != null) {
      return mem.fingerprint == fp ? mem : null;
    }
    try {
      final file = await _indexFileFor(key);
      if (!await file.exists()) return null;
      final raw = await file.readAsString();
      final decoded = jsonDecode(raw) as Map<String, dynamic>;
      final entry = ComicCoverIndexEntry.fromJson(decoded);
      if (entry.fingerprint != fp) {
        return null;
      }
      _memCache[key] = entry;
      return entry;
    } catch (_) {
      return null;
    }
  }

  /// 同步检查内存缓存中的指纹是否匹配（用于文件浏览器快速路径）。
  bool isFingerprintValidSync(BrowserItem item) {
    final mem = _memCache[item.cacheKey];
    if (mem == null) return false;
    return mem.fingerprint == fingerprintOf(item);
  }

  /// 仅校验指纹（内存优先，未命中则读取极小的单条 JSON 索引）。
  Future<bool> verifyFingerprint(BrowserItem item) async {
    final entry = await getValid(item);
    return entry != null && entry.isComic;
  }

  /// 写入或更新首页 ZIP 索引（含指纹）。
  Future<void> save(
    BrowserItem item, {
    required bool isComic,
    ZipImageEntry? firstEntry,
  }) async {
    final key = item.cacheKey;
    final record = ComicCoverIndexEntry(
      fingerprint: fingerprintOf(item),
      isComic: isComic,
      firstEntry: isComic ? firstEntry : null,
      updatedAtMs: DateTime.now().millisecondsSinceEpoch,
    );
    _memCache[key] = record;
    try {
      final file = await _indexFileFor(key);
      await file.writeAsString(jsonEncode(record.toJson()), flush: false);
    } catch (e) {
      // ignore: avoid_print
      print('[COMIC_COVER_INDEX_STORE] 捕获异常(L135): $e');
    }
  }

  /// 便捷方法：从已解析的中央目录列表中只持久化首页元数据。
  Future<void> saveFromEntries(
    BrowserItem item, {
    required bool isValidComic,
    required List<ZipImageEntry> entries,
  }) {
    return save(
      item,
      isComic: isValidComic && entries.isNotEmpty,
      firstEntry: entries.isNotEmpty ? entries.first : null,
    );
  }

  /// 失效指定压缩包的首页索引（内存 + 磁盘）。
  Future<void> invalidate(String cacheKey) async {
    _memCache.remove(cacheKey);
    try {
      final file = await _indexFileFor(cacheKey);
      if (await file.exists()) {
        await file.delete();
      }
    } catch (e) {
      // ignore: avoid_print
      print('[COMIC_COVER_INDEX_STORE] 捕获异常(L159): $e');
    }
  }

  /// 统计漫画封面索引磁盘缓存总字节数。
  Future<int> getDiskCacheBytes() async {
    try {
      final dir = await _ensureDir();
      int total = 0;
      await for (final entity in dir.list(followLinks: false)) {
        if (entity is File) {
          total += await entity.length();
        }
      }
      return total;
    } catch (_) {
      return 0;
    }
  }

  /// 清空全部漫画封面索引磁盘缓存。
  Future<void> clearDiskCache() async {
    try {
      final dir = await _ensureDir();
      await for (final entity in dir.list(followLinks: false)) {
        if (entity is File) {
          try {
            await entity.delete();
          } catch (e) {
            // ignore: avoid_print
            print('[COMIC_COVER_INDEX_STORE] 捕获异常(L186): $e');
          }
        }
      }
    } catch (e) {
      // ignore: avoid_print
      print('[COMIC_COVER_INDEX_STORE] 捕获异常(L189): $e');
    }
  }
}
