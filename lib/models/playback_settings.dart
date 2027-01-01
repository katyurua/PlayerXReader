import 'dart:convert';
import '../services/app_database.dart';

enum SeekPreviewLevel { off, conservative, balanced, aggressive }

enum SeekPreviewQuality { accurate, balanced, performance }

enum AudioLoudnessMode { off, track, album }

enum SubtitleScaleMode { video, fixed, window }

/// 夜间音频模式（动态范围压缩 DRC，抑制爆炸声等大动态峰值）。
enum NightAudioMode { off, normal, strong, test }

class PlaybackSettings {
  static const _prefsKey = 'playback_settings_v2';
  static const List<int> bufferSizeOptionsMb = [
    0, 16, 32, 64, 128, 256, 512, 1024, 2048,
  ];
  static const List<int> seekPreviewCacheOptionsMb = [
    128, 256, 512, 1024, 1536, 2048,
  ];
  static const List<double> loudnessTargetOptions = [-14.0, -16.0, -18.0];
  static const List<int> loudnessConcurrencyOptions = [1, 2, 3, 4, 6, 8];
  static const List<int> audioCrossfadeOptionsMs = [0, 1500, 3000, 5000, 8000];
  static const List<int> audioFadeOptionsMs = [0, 120, 250, 500];

  final int cacheSeconds;
  final int bufferSizeMb;
  final bool stopBufferOnExit;
  final int thumbnailConcurrency;
  final bool backgroundPlayback;
  final bool rememberAudioPosition;
  final SeekPreviewLevel seekPreviewLevel;
  final SeekPreviewQuality seekPreviewQuality;
  final bool thumbDebugOverlay;
  final bool seekPreviewDebug;
  final int seekPreviewCacheMb;

  /// 偏好音频语言（MKVToolNix / ISO 639-2 标准代码，逗号分隔按优先级排列，如 `jpn,chi,eng`）。
  final String preferredAudioLangs;

  /// 偏好字幕语言（MKVToolNix / ISO 639-2 标准代码，逗号分隔按优先级排列，如 `chi,zho,eng`）。
  final String preferredSubtitleLangs;
  final bool loudnessEnabled;
  final AudioLoudnessMode loudnessMode;
  final double loudnessTargetLufs;
  final bool loudnessPreventClipping;
  final bool loudnessAutoScanOnPlay;
  final int loudnessScanConcurrency;
  final bool audioBackgroundPlayback;
  final bool audioGaplessEnabled;
  final int audioCrossfadeMs;
  final int audioFadeOnPlayPauseMs;
  final double lyricsFontSize;
  final double lyricsLineHeight;
  final double lyricsLetterSpacing;
  final double lyricsLineSpacing;
  final bool lyricsCenterAlign;
  final bool audioShowLyrics;

  // 字幕样式与缩放设置
  final SubtitleScaleMode subtitleScaleMode;
  final double subtitleFontSize;
  final double subtitleScaleLandscape;
  final double subtitleScalePortrait;
  final int subtitlePos;
  final bool subtitleBold;
  final double subtitleBorderSize;
  final bool subtitleUseMargins;

  // 夜间音频模式（DRC 动态范围压缩）
  final NightAudioMode nightAudioMode;
  final bool fastRenderMode;

  const PlaybackSettings({
    this.cacheSeconds = 15,
    this.bufferSizeMb = 1024,
    this.stopBufferOnExit = true,
    this.thumbnailConcurrency = 1,
    this.backgroundPlayback = true,
    this.rememberAudioPosition = false,
    this.seekPreviewLevel = SeekPreviewLevel.aggressive,
    this.seekPreviewQuality = SeekPreviewQuality.performance,
    this.thumbDebugOverlay = false,
    this.seekPreviewDebug = false,
    this.seekPreviewCacheMb = 1024,
    this.preferredAudioLangs = '',
    this.preferredSubtitleLangs = '',
    this.loudnessEnabled = false,
    this.loudnessMode = AudioLoudnessMode.track,
    this.loudnessTargetLufs = -16.0,
    this.loudnessPreventClipping = true,
    this.loudnessAutoScanOnPlay = false,
    this.loudnessScanConcurrency = 4,
    this.audioBackgroundPlayback = true,
    this.audioGaplessEnabled = true,
    this.audioCrossfadeMs = 0,
    this.audioFadeOnPlayPauseMs = 120,
    this.lyricsFontSize = 25.0,
    this.lyricsLineHeight = 1.28,
    this.lyricsLetterSpacing = -0.2,
    this.lyricsLineSpacing = 10.0,
    this.lyricsCenterAlign = false,
    this.audioShowLyrics = true,
    this.subtitleScaleMode = SubtitleScaleMode.video,
    this.subtitleFontSize = 38.0,
    this.subtitleScaleLandscape = 1.0,
    this.subtitleScalePortrait = 1.0,
    this.subtitlePos = 100,
    this.subtitleBold = false,
    this.subtitleBorderSize = 1.6,
    this.subtitleUseMargins = false,
    this.nightAudioMode = NightAudioMode.off,
    this.fastRenderMode = false,
  });

  PlaybackSettings copyWith({
    int? cacheSeconds,
    int? bufferSizeMb,
    bool? stopBufferOnExit,
    int? thumbnailConcurrency,
    bool? backgroundPlayback,
    bool? rememberAudioPosition,
    SeekPreviewLevel? seekPreviewLevel,
    SeekPreviewQuality? seekPreviewQuality,
    bool? thumbDebugOverlay,
    bool? seekPreviewDebug,
    int? seekPreviewCacheMb,
    String? preferredAudioLangs,
    String? preferredSubtitleLangs,
    bool? loudnessEnabled,
    AudioLoudnessMode? loudnessMode,
    double? loudnessTargetLufs,
    bool? loudnessPreventClipping,
    bool? loudnessAutoScanOnPlay,
    int? loudnessScanConcurrency,
    bool? audioBackgroundPlayback,
    bool? audioGaplessEnabled,
    int? audioCrossfadeMs,
    int? audioFadeOnPlayPauseMs,
    double? lyricsFontSize,
    double? lyricsLineHeight,
    double? lyricsLetterSpacing,
    double? lyricsLineSpacing,
    bool? lyricsCenterAlign,
    bool? audioShowLyrics,
    SubtitleScaleMode? subtitleScaleMode,
    double? subtitleFontSize,
    double? subtitleScaleLandscape,
    double? subtitleScalePortrait,
    int? subtitlePos,
    bool? subtitleBold,
    double? subtitleBorderSize,
    bool? subtitleUseMargins,
    NightAudioMode? nightAudioMode,
    bool? fastRenderMode,
  }) {
    return PlaybackSettings(
      cacheSeconds: cacheSeconds ?? this.cacheSeconds,
      bufferSizeMb: bufferSizeMb ?? this.bufferSizeMb,
      stopBufferOnExit: stopBufferOnExit ?? this.stopBufferOnExit,
      thumbnailConcurrency:
          (thumbnailConcurrency ?? this.thumbnailConcurrency).clamp(1, 4),
      backgroundPlayback: backgroundPlayback ?? this.backgroundPlayback,
      rememberAudioPosition:
          rememberAudioPosition ?? this.rememberAudioPosition,
      seekPreviewLevel: seekPreviewLevel ?? this.seekPreviewLevel,
      seekPreviewQuality: seekPreviewQuality ?? this.seekPreviewQuality,
      thumbDebugOverlay: thumbDebugOverlay ?? this.thumbDebugOverlay,
      seekPreviewDebug: seekPreviewDebug ?? this.seekPreviewDebug,
      seekPreviewCacheMb: (seekPreviewCacheMb ?? this.seekPreviewCacheMb).clamp(128, 2048),
      preferredAudioLangs: preferredAudioLangs ?? this.preferredAudioLangs,
      preferredSubtitleLangs:
          preferredSubtitleLangs ?? this.preferredSubtitleLangs,
      loudnessEnabled: loudnessEnabled ?? this.loudnessEnabled,
      loudnessMode: loudnessMode ?? this.loudnessMode,
      loudnessTargetLufs: loudnessTargetLufs ?? this.loudnessTargetLufs,
      loudnessPreventClipping:
          loudnessPreventClipping ?? this.loudnessPreventClipping,
      loudnessAutoScanOnPlay:
          loudnessAutoScanOnPlay ?? this.loudnessAutoScanOnPlay,
      loudnessScanConcurrency:
          (loudnessScanConcurrency ?? this.loudnessScanConcurrency).clamp(1, 8),
      audioBackgroundPlayback:
          audioBackgroundPlayback ?? this.audioBackgroundPlayback,
      audioGaplessEnabled: audioGaplessEnabled ?? this.audioGaplessEnabled,
      audioCrossfadeMs:
          (audioCrossfadeMs ?? this.audioCrossfadeMs).clamp(0, 12000),
      audioFadeOnPlayPauseMs:
          (audioFadeOnPlayPauseMs ?? this.audioFadeOnPlayPauseMs).clamp(0, 1500),
      lyricsFontSize: (lyricsFontSize ?? this.lyricsFontSize).clamp(16.0, 38.0),
      lyricsLineHeight: (lyricsLineHeight ?? this.lyricsLineHeight).clamp(1.0, 2.0),
      lyricsLetterSpacing:
          (lyricsLetterSpacing ?? this.lyricsLetterSpacing).clamp(-1.0, 4.0),
      lyricsLineSpacing:
          (lyricsLineSpacing ?? this.lyricsLineSpacing).clamp(2.0, 28.0),
      lyricsCenterAlign: lyricsCenterAlign ?? this.lyricsCenterAlign,
      audioShowLyrics: audioShowLyrics ?? this.audioShowLyrics,
      subtitleScaleMode: subtitleScaleMode ?? this.subtitleScaleMode,
      subtitleFontSize:
          (subtitleFontSize ?? this.subtitleFontSize).clamp(20.0, 72.0),
      subtitleScaleLandscape:
          (subtitleScaleLandscape ?? this.subtitleScaleLandscape).clamp(0.5, 2.0),
      subtitleScalePortrait:
          (subtitleScalePortrait ?? this.subtitleScalePortrait).clamp(0.5, 2.0),
      subtitlePos: (subtitlePos ?? this.subtitlePos).clamp(50, 100),
      subtitleBold: subtitleBold ?? this.subtitleBold,
      subtitleBorderSize:
          (subtitleBorderSize ?? this.subtitleBorderSize).clamp(0.0, 5.0),
      subtitleUseMargins: subtitleUseMargins ?? this.subtitleUseMargins,
      nightAudioMode: nightAudioMode ?? this.nightAudioMode,
      fastRenderMode: fastRenderMode ?? this.fastRenderMode,
    );
  }

  Map<String, dynamic> toJson() => {
        'cacheSeconds': cacheSeconds,
        'bufferSizeMb': bufferSizeMb,
        'stopBufferOnExit': stopBufferOnExit,
        'thumbnailConcurrency': thumbnailConcurrency,
        'backgroundPlayback': backgroundPlayback,
        'rememberAudioPosition': rememberAudioPosition,
        'seekPreviewLevel': seekPreviewLevel.name,
        'seekPreviewQuality': seekPreviewQuality.name,
        'thumbDebugOverlay': thumbDebugOverlay,
        'seekPreviewDebug': seekPreviewDebug,
        'seekPreviewCacheMb': seekPreviewCacheMb,
        'preferredAudioLangs': preferredAudioLangs,
        'preferredSubtitleLangs': preferredSubtitleLangs,
        'loudnessEnabled': loudnessEnabled,
        'loudnessMode': loudnessMode.name,
        'loudnessTargetLufs': loudnessTargetLufs,
        'loudnessPreventClipping': loudnessPreventClipping,
        'loudnessAutoScanOnPlay': loudnessAutoScanOnPlay,
        'loudnessScanConcurrency': loudnessScanConcurrency,
        'audioBackgroundPlayback': audioBackgroundPlayback,
        'audioGaplessEnabled': audioGaplessEnabled,
        'audioCrossfadeMs': audioCrossfadeMs,
        'audioFadeOnPlayPauseMs': audioFadeOnPlayPauseMs,
        'lyricsFontSize': lyricsFontSize,
        'lyricsLineHeight': lyricsLineHeight,
        'lyricsLetterSpacing': lyricsLetterSpacing,
        'lyricsLineSpacing': lyricsLineSpacing,
        'lyricsCenterAlign': lyricsCenterAlign,
        'audioShowLyrics': audioShowLyrics,
        'subtitleScaleMode': subtitleScaleMode.name,
        'subtitleFontSize': subtitleFontSize,
        'subtitleScaleLandscape': subtitleScaleLandscape,
        'subtitleScalePortrait': subtitleScalePortrait,
        'subtitlePos': subtitlePos,
        'subtitleBold': subtitleBold,
        'subtitleBorderSize': subtitleBorderSize,
        'subtitleUseMargins': subtitleUseMargins,
        'nightAudioMode': nightAudioMode.name,
        'fastRenderMode': fastRenderMode,
      };

  factory PlaybackSettings.fromJson(Map<String, dynamic> json) {
    return PlaybackSettings(
      cacheSeconds: (json['cacheSeconds'] as num?)?.toInt() ?? 15,
      bufferSizeMb: (json['bufferSizeMb'] as num?)?.toInt() ?? 1024,
      stopBufferOnExit: json['stopBufferOnExit'] as bool? ?? true,
      thumbnailConcurrency:
          ((json['thumbnailConcurrency'] as num?)?.toInt() ?? 1).clamp(1, 4),
      backgroundPlayback: json['backgroundPlayback'] as bool? ?? true,
      rememberAudioPosition: json['rememberAudioPosition'] as bool? ?? false,
      seekPreviewLevel: SeekPreviewLevel.values.firstWhere(
        (m) => m.name == (json['seekPreviewLevel'] as String?),
        orElse: () => SeekPreviewLevel.aggressive,
      ),
      seekPreviewQuality: SeekPreviewQuality.values.firstWhere(
        (m) => m.name == (json['seekPreviewQuality'] as String?),
        orElse: () => SeekPreviewQuality.performance,
      ),
      thumbDebugOverlay: json['thumbDebugOverlay'] as bool? ?? false,
      seekPreviewDebug: json['seekPreviewDebug'] as bool? ?? false,
      seekPreviewCacheMb:
          ((json['seekPreviewCacheMb'] as num?)?.toInt() ?? 1024).clamp(128, 2048),
      preferredAudioLangs: json['preferredAudioLangs'] as String? ?? '',
      preferredSubtitleLangs: json['preferredSubtitleLangs'] as String? ?? '',
      loudnessEnabled: json['loudnessEnabled'] as bool? ?? false,
      loudnessMode: AudioLoudnessMode.values.firstWhere(
        (m) => m.name == (json['loudnessMode'] as String?),
        orElse: () => AudioLoudnessMode.track,
      ),
      loudnessTargetLufs:
          (json['loudnessTargetLufs'] as num?)?.toDouble() ?? -16.0,
      loudnessPreventClipping: json['loudnessPreventClipping'] as bool? ?? true,
      loudnessAutoScanOnPlay: json['loudnessAutoScanOnPlay'] as bool? ?? false,
      loudnessScanConcurrency:
          ((json['loudnessScanConcurrency'] as num?)?.toInt() ?? 4).clamp(1, 8),
      audioBackgroundPlayback: json['audioBackgroundPlayback'] as bool? ?? true,
      audioGaplessEnabled: json['audioGaplessEnabled'] as bool? ?? true,
      audioCrossfadeMs:
          ((json['audioCrossfadeMs'] as num?)?.toInt() ?? 0).clamp(0, 12000),
      audioFadeOnPlayPauseMs:
          ((json['audioFadeOnPlayPauseMs'] as num?)?.toInt() ?? 120)
              .clamp(0, 1500),
      lyricsFontSize: ((json['lyricsFontSize'] as num?)?.toDouble() ?? 25.0).clamp(16.0, 38.0),
      lyricsLineHeight: ((json['lyricsLineHeight'] as num?)?.toDouble() ?? 1.28).clamp(1.0, 2.0),
      lyricsLetterSpacing: ((json['lyricsLetterSpacing'] as num?)?.toDouble() ?? -0.2).clamp(-1.0, 4.0),
      lyricsLineSpacing: ((json['lyricsLineSpacing'] as num?)?.toDouble() ?? 10.0).clamp(2.0, 28.0),
      lyricsCenterAlign: json['lyricsCenterAlign'] as bool? ?? false,
      audioShowLyrics: json['audioShowLyrics'] as bool? ?? true,
      subtitleScaleMode: SubtitleScaleMode.values.firstWhere(
        (m) => m.name == (json['subtitleScaleMode'] as String?),
        orElse: () => SubtitleScaleMode.video,
      ),
      subtitleFontSize:
          ((json['subtitleFontSize'] as num?)?.toDouble() ?? 38.0).clamp(20.0, 72.0),
      subtitleScaleLandscape:
          ((json['subtitleScaleLandscape'] as num?)?.toDouble() ?? 1.0)
              .clamp(0.5, 2.0),
      subtitleScalePortrait:
          ((json['subtitleScalePortrait'] as num?)?.toDouble() ?? 1.0)
              .clamp(0.5, 2.0),
      subtitlePos: ((json['subtitlePos'] as num?)?.toInt() ?? 100).clamp(50, 100),
      subtitleBold: json['subtitleBold'] as bool? ?? false,
      subtitleBorderSize:
          ((json['subtitleBorderSize'] as num?)?.toDouble() ?? 1.6).clamp(0.0, 5.0),
      subtitleUseMargins: json['subtitleUseMargins'] as bool? ?? false,
      nightAudioMode: NightAudioMode.values.firstWhere(
        (e) => e.name == (json['nightAudioMode'] as String?),
        orElse: () => NightAudioMode.off,
      ),
      fastRenderMode: json['fastRenderMode'] as bool? ?? false,
    );
  }

  /// 解析逗号/空格分隔的语言优先级列表，标准化为小写。
  static List<String> parseLanguageCodes(String raw) {
    return raw
        .split(RegExp(r'[,，\s]+'))
        .map((e) => e.trim().toLowerCase())
        .where((e) => e.isNotEmpty)
        .toList();
  }

  /// MKVToolNix / ISO 639-2B / 639-2T / 639-1 常见同义语言代码组。
  static const List<Set<String>> _langSynonymGroups = [
    {'chi', 'zho', 'zh', 'chs', 'cht', 'cmn', 'yue', 'zh-cn', 'zh-tw', 'zh-hk', 'zh-hans', 'zh-hant'},
    {'eng', 'en', 'en-us', 'en-gb'},
    {'jpn', 'ja', 'jp'},
    {'kor', 'ko'},
    {'fre', 'fra', 'fr'},
    {'ger', 'deu', 'de'},
    {'spa', 'es'},
    {'rus', 'ru'},
    {'ita', 'it'},
    {'por', 'pt'},
  ];

  /// 判断轨道语言/标题是否匹配指定的标准语言代码（兼容 MKVToolNix 的 `eng`/`chi`/`jpn` 及 `zh-Hans`/`zho`/`ja` 等变体）。
  static bool matchesLanguage(
    String? trackLang,
    String? trackTitle,
    String prefCode,
  ) {
    final pref = prefCode.trim().toLowerCase();
    if (pref.isEmpty) return false;
    final lang = (trackLang ?? '').trim().toLowerCase();

    Set<String> group = {pref};
    for (final g in _langSynonymGroups) {
      if (g.contains(pref)) {
        group = g;
        break;
      }
    }

    if (lang.isNotEmpty && lang != 'und') {
      if (group.contains(lang)) return true;
      for (final code in group) {
        if (lang.startsWith('$code-') || lang.startsWith('${code}_')) {
          return true;
        }
      }
      return false;
    }

    // 当封装未填写语言标签（或为 und）时，对中文做常见标题兜底匹配
    if (group.contains('chi') && trackTitle != null) {
      final t = trackTitle.toLowerCase();
      if (t.contains('chs') ||
          t.contains('cht') ||
          t.contains('中文') ||
          t.contains('简体') ||
          t.contains('繁体') ||
          t.contains('国语') ||
          t.contains('粤语')) {
        return true;
      }
    }
    return false;
  }

  /// 根据当前方向生成 mpv 字幕相关属性键值对（单一真源，供播放器和自检共用）。
  Map<String, String> buildMpvSubtitleProps({required bool isLandscape}) {
    final String scaleByWindow;
    final String scaleWithWindow;
    final String assScaleWithWindow;
    switch (subtitleScaleMode) {
      case SubtitleScaleMode.video:
        scaleByWindow = 'yes';
        scaleWithWindow = 'no';
        assScaleWithWindow = 'no';
        break;
      case SubtitleScaleMode.fixed:
        scaleByWindow = 'no';
        scaleWithWindow = 'no';
        assScaleWithWindow = 'no';
        break;
      case SubtitleScaleMode.window:
        scaleByWindow = 'yes';
        scaleWithWindow = 'yes';
        assScaleWithWindow = 'yes';
        break;
    }
    final scale = isLandscape ? subtitleScaleLandscape : subtitleScalePortrait;
    return <String, String>{
      'sub-scale-by-window': scaleByWindow,
      'sub-scale-with-window': scaleWithWindow,
      'sub-ass-scale-with-window': assScaleWithWindow,
      'sub-use-margins': subtitleUseMargins ? 'yes' : 'no',
      'osd-scale-by-window': 'no',
      'sub-font-size': subtitleFontSize.round().toString(),
      'sub-scale': scale.toStringAsFixed(2),
      'sub-pos': subtitlePos.toString(),
      'sub-bold': subtitleBold ? 'yes' : 'no',
      'sub-border-size': subtitleBorderSize.toStringAsFixed(1),
    };
  }

  /// 夜间音频模式对应的 mpv `af` 滤镜链（使用 FFmpeg 通用线性幅值参数，兼容全版本 libavfilter）。
  String get nightAudioAf => afForNightAudioMode(nightAudioMode);

  /// Always keeps scaletempo2 in the mpv audio filter graph so live speed
  /// toggles (e.g. long-press 1x -> 2x -> 1x) never trigger dynamic filter
  /// insertion/removal stalls on Android AudioTrack.
  static String afWithScaletempo(NightAudioMode mode) {
    final base = afForNightAudioMode(mode);
    return base.isEmpty ? 'scaletempo2' : '$base,scaletempo2';
  }

  static String afForNightAudioMode(NightAudioMode mode) {
    switch (mode) {
      case NightAudioMode.off:
        return '';
      case NightAudioMode.normal:
        // -21dB(0.089) 阈值, 4:1 压缩, +2dB(1.26) 补偿，轻度压平大动态
        return 'lavfi=[acompressor=threshold=0.089:ratio=4:attack=10:release=150:makeup=1.26:knee=4]';
      case NightAudioMode.strong:
        // -28dB(0.040) 阈值, 10:1 压缩, +4dB(1.58) 补偿 + -6dB(0.50) 峰值限幅
        return 'lavfi=[acompressor=threshold=0.040:ratio=10:attack=5:release=120:makeup=1.58:knee=3,alimiter=limit=0.50:attack=2:release=50:level=disabled]';
      case NightAudioMode.test:
        // 测试档位：动态归一化 + 20:1 超强压缩 + -12dB(0.25) 硬限幅，一听便知是否生效
        return 'lavfi=[dynaudnorm=f=75:g=5:p=0.9:m=15:r=0.9,acompressor=threshold=0.016:ratio=20:attack=2:release=60:makeup=2.0:knee=2,alimiter=limit=0.25:attack=1:release=30:level=disabled]';
    }
  }

  static String labelForNightAudioMode(NightAudioMode mode) {
    switch (mode) {
      case NightAudioMode.off:
        return '关闭';
      case NightAudioMode.normal:
        return '普通';
      case NightAudioMode.strong:
        return '强力';
      case NightAudioMode.test:
        return '测试（超强压缩）';
    }
  }

  static String descForNightAudioMode(NightAudioMode mode) {
    switch (mode) {
      case NightAudioMode.off:
        return '保留原始音频动态范围，不启用音频滤镜';
      case NightAudioMode.normal:
        return '轻度压制爆炸声/尖叫等峰值（4:1），保留自然听感';
      case NightAudioMode.strong:
        return '强力压缩大动态（10:1 + -6dB 限幅），适合深夜观影';
      case NightAudioMode.test:
        return '极端压缩（动态归一化 + 20:1 + -12dB 硬限幅），用于快速验证是否生效';
    }
  }

  static PlaybackSettings? _cached;

  static PlaybackSettings? get cached => _cached;

  static Future<PlaybackSettings> load({bool forceRefresh = false}) async {
    if (!forceRefresh && _cached != null) return _cached!;
    final raw = await AppDatabase.instance.getKv(_prefsKey);
    if (raw == null || raw.isEmpty) {
      return _cached = const PlaybackSettings();
    }
    try {
      return _cached = PlaybackSettings.fromJson(
        jsonDecode(raw) as Map<String, dynamic>,
      );
    } catch (_) {
      return _cached = const PlaybackSettings();
    }
  }

  Future<void> save() async {
    _cached = this;
    await AppDatabase.instance.setKv(_prefsKey, jsonEncode(toJson()));
  }
}
