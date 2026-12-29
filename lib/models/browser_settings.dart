import 'dart:convert';
import '../services/app_database.dart';

class BrowserSettings {
  static const _prefsKey = 'browser_settings_v1';

  final double listThumbWidth; // 80..150, height = width * 9 / 16
  final double listVerticalPadding; // 0..16 px
  final double albumThumbSize; // 64..150, 1:1 square
  final double albumVerticalPadding; // 0..16 px

  final bool autoAlbumKeywordEnabled;
  final String albumKeywords;
  final bool autoAlbumByFilesEnabled;
  final bool autoAlbumByFilesCheckSubDir;
  final String autoAlbumSubDirWhitelist;
  final bool expComicThumbCompress;
  final bool expThumbSlimFfmpeg;
  final bool expThumbScrollDebounceCancel;
  final bool expNeteaseLyricDownload;
  final bool expCachedMusicEnabled;
  final int expCachedMusicBitrateKbps;
  final int expCachedMusicConcurrency;

  const BrowserSettings({
    this.listThumbWidth = 112.0,
    this.listVerticalPadding = 4.0,
    this.albumThumbSize = 84.0,
    this.albumVerticalPadding = 6.0,
    this.autoAlbumKeywordEnabled = false,
    this.albumKeywords = '',
    this.autoAlbumByFilesEnabled = false,
    this.autoAlbumByFilesCheckSubDir = true,
    this.autoAlbumSubDirWhitelist = '',
    this.expComicThumbCompress = true,
    this.expThumbSlimFfmpeg = false,
    this.expThumbScrollDebounceCancel = false,
    this.expNeteaseLyricDownload = false,
    this.expCachedMusicEnabled = false,
    this.expCachedMusicBitrateKbps = 128,
    this.expCachedMusicConcurrency = 2,
  });

  double get listThumbHeight => listThumbWidth * 9.0 / 16.0;

  BrowserSettings copyWith({
    double? listThumbWidth,
    double? listVerticalPadding,
    double? albumThumbSize,
    double? albumVerticalPadding,
    bool? autoAlbumKeywordEnabled,
    String? albumKeywords,
    bool? autoAlbumByFilesEnabled,
    bool? autoAlbumByFilesCheckSubDir,
    String? autoAlbumSubDirWhitelist,
    bool? expComicThumbCompress,
    bool? expThumbSlimFfmpeg,
    bool? expThumbScrollDebounceCancel,
    bool? expNeteaseLyricDownload,
    bool? expCachedMusicEnabled,
    int? expCachedMusicBitrateKbps,
    int? expCachedMusicConcurrency,
  }) {
    return BrowserSettings(
      listThumbWidth: (listThumbWidth ?? this.listThumbWidth).clamp(80.0, 150.0),
      listVerticalPadding:
          (listVerticalPadding ?? this.listVerticalPadding).clamp(0.0, 16.0),
      albumThumbSize: (albumThumbSize ?? this.albumThumbSize).clamp(64.0, 150.0),
      albumVerticalPadding:
          (albumVerticalPadding ?? this.albumVerticalPadding).clamp(0.0, 16.0),
      autoAlbumKeywordEnabled:
          autoAlbumKeywordEnabled ?? this.autoAlbumKeywordEnabled,
      albumKeywords: albumKeywords ?? this.albumKeywords,
      autoAlbumByFilesEnabled:
          autoAlbumByFilesEnabled ?? this.autoAlbumByFilesEnabled,
      autoAlbumByFilesCheckSubDir:
          autoAlbumByFilesCheckSubDir ?? this.autoAlbumByFilesCheckSubDir,
      autoAlbumSubDirWhitelist:
          autoAlbumSubDirWhitelist ?? this.autoAlbumSubDirWhitelist,
      expComicThumbCompress:
          expComicThumbCompress ?? this.expComicThumbCompress,
      expThumbSlimFfmpeg: expThumbSlimFfmpeg ?? this.expThumbSlimFfmpeg,
      expThumbScrollDebounceCancel:
          expThumbScrollDebounceCancel ?? this.expThumbScrollDebounceCancel,
      expNeteaseLyricDownload:
          expNeteaseLyricDownload ?? this.expNeteaseLyricDownload,
      expCachedMusicEnabled:
          expCachedMusicEnabled ?? this.expCachedMusicEnabled,
      expCachedMusicBitrateKbps:
          (expCachedMusicBitrateKbps ?? this.expCachedMusicBitrateKbps).clamp(64, 256),
      expCachedMusicConcurrency:
          (expCachedMusicConcurrency ?? this.expCachedMusicConcurrency).clamp(1, 6),
    );
  }

  /// 按行匹配关键词（支持普通关键词/符号、通配符 `*`/`?`、正则表达式 `/.../` 或 `regex:` 或 `^...$`）。
  /// 全部规则均不区分大小写。
  bool matchesAlbumKeyword(String folderName) {
    if (!autoAlbumKeywordEnabled) return false;
    return matchesKeywordRules(albumKeywords, folderName);
  }

  /// 模式 2 子文件夹名关键词白名单匹配（语法与模式 1 完全一致）。
  bool matchesAlbumSubDirWhitelist(String folderName) {
    return matchesKeywordRules(autoAlbumSubDirWhitelist, folderName);
  }

  static bool matchesKeywordRules(String rawRules, String folderName) {
    if (rawRules.trim().isEmpty) return false;
    final target = folderName.trim();
    if (target.isEmpty) return false;
    final targetLower = target.toLowerCase();

    for (final rawLine in rawRules.split('\n')) {
      final rule = rawLine.trim();
      if (rule.isEmpty) continue;

      // 1. 显式正则：/pattern/ 或 regex:pattern 或 ^ / $ 锚点
      if (rule.length >= 2 && rule.startsWith('/') && rule.endsWith('/')) {
        final pat = rule.substring(1, rule.length - 1);
        if (_tryRegexMatch(pat, target)) return true;
        continue;
      }
      if (rule.toLowerCase().startsWith('regex:')) {
        final pat = rule.substring(6).trim();
        if (_tryRegexMatch(pat, target)) return true;
        continue;
      }
      if (rule.startsWith('^') || rule.endsWith(r'$')) {
        if (_tryRegexMatch(rule, target)) return true;
        continue;
      }

      // 2. 通配符：含 * 或 ?
      if (rule.contains('*') || rule.contains('?')) {
        final buf = StringBuffer();
        for (int i = 0; i < rule.length; i++) {
          final ch = rule[i];
          if (ch == '*') {
            buf.write('.*');
          } else if (ch == '?') {
            buf.write('.');
          } else {
            buf.write(RegExp.escape(ch));
          }
        }
        if (_tryRegexMatch(buf.toString(), target)) return true;
        continue;
      }

      // 3. 普通关键词 / 符号：不区分大小写包含匹配
      if (targetLower.contains(rule.toLowerCase())) return true;
    }
    return false;
  }

  static bool _tryRegexMatch(String pattern, String input) {
    if (pattern.isEmpty) return false;
    try {
      return RegExp(pattern, caseSensitive: false).hasMatch(input);
    } catch (_) {
      return false;
    }
  }

  Map<String, dynamic> toJson() => {
        'listThumbWidth': listThumbWidth,
        'listVerticalPadding': listVerticalPadding,
        'albumThumbSize': albumThumbSize,
        'albumVerticalPadding': albumVerticalPadding,
        'autoAlbumKeywordEnabled': autoAlbumKeywordEnabled,
        'albumKeywords': albumKeywords,
        'autoAlbumByFilesEnabled': autoAlbumByFilesEnabled,
        'autoAlbumByFilesCheckSubDir': autoAlbumByFilesCheckSubDir,
        'autoAlbumSubDirWhitelist': autoAlbumSubDirWhitelist,
        'expComicThumbCompress': expComicThumbCompress,
        'expThumbSlimFfmpeg': expThumbSlimFfmpeg,
        'expThumbScrollDebounceCancel': expThumbScrollDebounceCancel,
        'expNeteaseLyricDownload': expNeteaseLyricDownload,
        'expCachedMusicEnabled': expCachedMusicEnabled,
        'expCachedMusicBitrateKbps': expCachedMusicBitrateKbps,
        'expCachedMusicConcurrency': expCachedMusicConcurrency,
      };

  factory BrowserSettings.fromJson(Map<String, dynamic> json) {
    return BrowserSettings(
      listThumbWidth:
          ((json['listThumbWidth'] as num?)?.toDouble() ?? 112.0).clamp(80.0, 150.0),
      listVerticalPadding:
          ((json['listVerticalPadding'] as num?)?.toDouble() ?? 4.0).clamp(0.0, 16.0),
      albumThumbSize:
          ((json['albumThumbSize'] as num?)?.toDouble() ?? 84.0).clamp(64.0, 150.0),
      albumVerticalPadding:
          ((json['albumVerticalPadding'] as num?)?.toDouble() ?? 6.0).clamp(0.0, 16.0),
      autoAlbumKeywordEnabled:
          json['autoAlbumKeywordEnabled'] as bool? ?? false,
      albumKeywords: json['albumKeywords'] as String? ?? '',
      autoAlbumByFilesEnabled:
          json['autoAlbumByFilesEnabled'] as bool? ?? false,
      autoAlbumByFilesCheckSubDir:
          json['autoAlbumByFilesCheckSubDir'] as bool? ?? true,
      autoAlbumSubDirWhitelist:
          json['autoAlbumSubDirWhitelist'] as String? ?? '',
      expComicThumbCompress:
          json['expComicThumbCompress'] as bool? ?? true,
      expThumbSlimFfmpeg: json['expThumbSlimFfmpeg'] as bool? ?? false,
      expThumbScrollDebounceCancel:
          json['expThumbScrollDebounceCancel'] as bool? ?? false,
      expNeteaseLyricDownload:
          json['expNeteaseLyricDownload'] as bool? ?? false,
      expCachedMusicEnabled:
          json['expCachedMusicEnabled'] as bool? ?? false,
      expCachedMusicBitrateKbps:
          ((json['expCachedMusicBitrateKbps'] as num?)?.toInt() ?? 128).clamp(64, 256),
      expCachedMusicConcurrency:
          ((json['expCachedMusicConcurrency'] as num?)?.toInt() ?? 2).clamp(1, 6),
    );
  }

  static BrowserSettings? _cached;

  static BrowserSettings? get cached => _cached;

  static Future<BrowserSettings> load({bool forceRefresh = false}) async {
    if (!forceRefresh && _cached != null) return _cached!;
    final raw = await AppDatabase.instance.getKv(_prefsKey);
    if (raw == null || raw.isEmpty) {
      return _cached = const BrowserSettings();
    }
    try {
      return _cached = BrowserSettings.fromJson(
        jsonDecode(raw) as Map<String, dynamic>,
      );
    } catch (_) {
      return _cached = const BrowserSettings();
    }
  }

  Future<void> save() async {
    _cached = this;
    await AppDatabase.instance.setKv(_prefsKey, jsonEncode(toJson()));
  }
}
