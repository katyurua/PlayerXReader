import 'dart:convert';
import 'package:flutter/material.dart';
import '../services/app_database.dart';

enum ComicVerticalEngine {
  native('原生模式', '与左右翻页一致的 Flutter 原生渲染，支持缩放算法与锐化滤镜'),
  webview('WebView 模式 (默认)', '将图片映射为本地 HTTP 地址，交由 Chromium WebView 渲染条漫');

  final String label;
  final String desc;
  const ComicVerticalEngine(this.label, this.desc);

  static ComicVerticalEngine fromName(String? name) {
    for (final v in ComicVerticalEngine.values) {
      if (v.name == name) return v;
    }
    return ComicVerticalEngine.webview;
  }
}

enum ComicScaleAlgorithm {
  lanczos('Lanczos', FilterQuality.high),
  bicubic('Bicubic', FilterQuality.medium),
  bilinear('Bilinear', FilterQuality.low);

  final String label;
  final FilterQuality filterQuality;
  const ComicScaleAlgorithm(this.label, this.filterQuality);

  static ComicScaleAlgorithm fromName(String? name) {
    for (final v in ComicScaleAlgorithm.values) {
      if (v.name == name) return v;
    }
    return ComicScaleAlgorithm.lanczos;
  }
}

enum ComicDownscaleAlgorithm {
  nearest('最快 (邻近插值 Nearest)', '速度极快、CPU 占用极低，适合快速浏览'),
  linear('第二快 (双线性 Bilinear)', '速度很快且画面平滑，适合绝大多数漫画'),
  bicubic('高质量 (双三次 Bicubic)', '细节更锐利平滑，兼顾画质与性能'),
  lanczos('最高质量 (Lanczos-3)', '三阶 Sinc 卷积重采样，抗锯齿与网点还原最佳');

  final String label;
  final String desc;
  const ComicDownscaleAlgorithm(this.label, this.desc);

  static ComicDownscaleAlgorithm fromName(String? name) {
    for (final v in ComicDownscaleAlgorithm.values) {
      if (v.name == name) return v;
    }
    return ComicDownscaleAlgorithm.linear;
  }
}

enum ComicDownscaleFormat {
  jpeg('JPEG (体积小、编码最快)', '按下方画质参数压缩输出 JPEG，适合绝大多数漫画'),
  png('PNG (无损、保留透明)', '无损输出并保留透明通道，体积较大'),
  auto('自动 (透明用 PNG，其余 JPEG)', '检测到透明像素时输出 PNG，否则输出指定画质 JPEG');

  final String label;
  final String desc;
  const ComicDownscaleFormat(this.label, this.desc);

  static ComicDownscaleFormat fromName(String? name) {
    for (final v in ComicDownscaleFormat.values) {
      if (v.name == name) return v;
    }
    return ComicDownscaleFormat.jpeg;
  }
}

enum ComicSharpenFilter {
  standard('标准锐化 (十字增强)', [0, -1, 0, -1, 5, -1, 0, -1, 0]),
  strong('强力锐化 (八邻域边缘)', [-1, -1, -1, -1, 9, -1, -1, -1, -1]),
  detail('细节柔锐 (网点保留)', [0, -0.5, 0, -0.5, 3, -0.5, 0, -0.5, 0]);

  final String label;
  final List<num> kernel;
  const ComicSharpenFilter(this.label, this.kernel);

  static ComicSharpenFilter fromName(String? name) {
    for (final v in ComicSharpenFilter.values) {
      if (v.name == name) return v;
    }
    return ComicSharpenFilter.standard;
  }
}


enum ExpSharpenMode {
  nativeCpu,
  nativeGpu;

  static ExpSharpenMode fromName(String? name) {
    for (final v in ExpSharpenMode.values) {
      if (v.name == name) return v;
    }
    return ExpSharpenMode.nativeCpu;
  }
}

enum ExpHighOrderMode {
  dartOptimized,
  nativeMultiStage;

  static ExpHighOrderMode fromName(String? name) {
    for (final v in ExpHighOrderMode.values) {
      if (v.name == name) return v;
    }
    return ExpHighOrderMode.dartOptimized;
  }
}

enum ExpZipInflateMode {
  dartIoZlib,
  androidInflater;

  static ExpZipInflateMode fromName(String? name) {
    for (final v in ExpZipInflateMode.values) {
      if (v.name == name) return v;
    }
    return ExpZipInflateMode.dartIoZlib;
  }
}

class ComicSettings {
  static const _prefsKey = 'comic_settings_v2';
  static const List<int> cacheSizeOptionsMb = [32, 64, 128, 256, 512, 1024, 2048];
  static const List<int> downscaleShortEdgeOptions = [720, 900, 1080, 1440, 2160];

  final int verticalDividerPx; // 1..10
  final int slideshowSeconds; // 1..60
  final ComicScaleAlgorithm scaleAlgorithm;
  final int prefetchPages; // 1..15
  final int cacheSizeMb; // 32..2048, default 1024
  final bool sharpenEnabled;
  final ComicSharpenFilter sharpenFilter;
  final double sharpenStrength; // 0.1..2.0

  // 自动 Downscale 设置
  final bool autoDownscale;
  final int downscaleShortEdge; // 以短边计，默认 1080
  final ComicDownscaleAlgorithm downscaleAlgorithm;
  final int downscaleConcurrency; // 并行任务数 1..6
  final ComicDownscaleFormat downscaleFormat;
  final int downscaleQuality; // 30..100, default 70
  final bool downscaleNativeEngine;
  final bool downscaleZeroReencodeNative;
  final bool downscaleDebug;
  final ComicVerticalEngine verticalEngine;
  final bool rememberComicPosition;
  final bool expSharpenAccel;
  final ExpSharpenMode expSharpenMode;
  final bool expHighOrderAccel;
  final ExpHighOrderMode expHighOrderMode;
  final bool expZipInflateAccel;
  final ExpZipInflateMode expZipInflateMode;

  const ComicSettings({
    this.verticalDividerPx = 2,
    this.slideshowSeconds = 5,
    this.scaleAlgorithm = ComicScaleAlgorithm.lanczos,
    this.prefetchPages = 1,
    this.cacheSizeMb = 1024,
    this.sharpenEnabled = false,
    this.sharpenFilter = ComicSharpenFilter.standard,
    this.sharpenStrength = 0.6,
    this.autoDownscale = false,
    this.downscaleShortEdge = 1080,
    this.downscaleAlgorithm = ComicDownscaleAlgorithm.linear,
    this.downscaleConcurrency = 2,
    this.downscaleFormat = ComicDownscaleFormat.jpeg,
    this.downscaleQuality = 70,
    this.downscaleNativeEngine = false,
    this.downscaleZeroReencodeNative = false,
    this.downscaleDebug = false,
    this.verticalEngine = ComicVerticalEngine.webview,
    this.rememberComicPosition = false,
    this.expSharpenAccel = false,
    this.expSharpenMode = ExpSharpenMode.nativeCpu,
    this.expHighOrderAccel = false,
    this.expHighOrderMode = ExpHighOrderMode.dartOptimized,
    this.expZipInflateAccel = false,
    this.expZipInflateMode = ExpZipInflateMode.dartIoZlib,
  });

  ComicSettings copyWith({
    int? verticalDividerPx,
    int? slideshowSeconds,
    ComicScaleAlgorithm? scaleAlgorithm,
    int? prefetchPages,
    int? cacheSizeMb,
    bool? sharpenEnabled,
    ComicSharpenFilter? sharpenFilter,
    double? sharpenStrength,
    bool? autoDownscale,
    int? downscaleShortEdge,
    ComicDownscaleAlgorithm? downscaleAlgorithm,
    int? downscaleConcurrency,
    ComicDownscaleFormat? downscaleFormat,
    int? downscaleQuality,
    bool? downscaleNativeEngine,
    bool? downscaleZeroReencodeNative,
    bool? downscaleDebug,
    ComicVerticalEngine? verticalEngine,
    bool? rememberComicPosition,
    bool? expSharpenAccel,
    ExpSharpenMode? expSharpenMode,
    bool? expHighOrderAccel,
    ExpHighOrderMode? expHighOrderMode,
    bool? expZipInflateAccel,
    ExpZipInflateMode? expZipInflateMode,
  }) {
    return ComicSettings(
      verticalDividerPx: (verticalDividerPx ?? this.verticalDividerPx).clamp(1, 10),
      slideshowSeconds: (slideshowSeconds ?? this.slideshowSeconds).clamp(1, 60),
      scaleAlgorithm: scaleAlgorithm ?? this.scaleAlgorithm,
      prefetchPages: (prefetchPages ?? this.prefetchPages).clamp(1, 15),
      cacheSizeMb: (cacheSizeMb ?? this.cacheSizeMb).clamp(32, 2048),
      sharpenEnabled: sharpenEnabled ?? this.sharpenEnabled,
      sharpenFilter: sharpenFilter ?? this.sharpenFilter,
      sharpenStrength: (sharpenStrength ?? this.sharpenStrength).clamp(0.1, 2.0),
      autoDownscale: autoDownscale ?? this.autoDownscale,
      downscaleShortEdge: (downscaleShortEdge ?? this.downscaleShortEdge).clamp(480, 2160),
      downscaleAlgorithm: downscaleAlgorithm ?? this.downscaleAlgorithm,
      downscaleConcurrency: (downscaleConcurrency ?? this.downscaleConcurrency).clamp(1, 6),
      downscaleFormat: downscaleFormat ?? this.downscaleFormat,
      downscaleQuality: (downscaleQuality ?? this.downscaleQuality).clamp(30, 100),
      downscaleNativeEngine: downscaleNativeEngine ?? this.downscaleNativeEngine,
      downscaleZeroReencodeNative: downscaleZeroReencodeNative ?? this.downscaleZeroReencodeNative,
      downscaleDebug: downscaleDebug ?? this.downscaleDebug,
      verticalEngine: verticalEngine ?? this.verticalEngine,
      rememberComicPosition: rememberComicPosition ?? this.rememberComicPosition,
      expSharpenAccel: expSharpenAccel ?? this.expSharpenAccel,
      expSharpenMode: expSharpenMode ?? this.expSharpenMode,
      expHighOrderAccel: expHighOrderAccel ?? this.expHighOrderAccel,
      expHighOrderMode: expHighOrderMode ?? this.expHighOrderMode,
      expZipInflateAccel: expZipInflateAccel ?? this.expZipInflateAccel,
      expZipInflateMode: expZipInflateMode ?? this.expZipInflateMode,
    );
  }

  Map<String, dynamic> toJson() => {
        'verticalDividerPx': verticalDividerPx,
        'slideshowSeconds': slideshowSeconds,
        'scaleAlgorithm': scaleAlgorithm.name,
        'prefetchPages': prefetchPages,
        'cacheSizeMb': cacheSizeMb,
        'sharpenEnabled': sharpenEnabled,
        'sharpenFilter': sharpenFilter.name,
        'sharpenStrength': sharpenStrength,
        'autoDownscale': autoDownscale,
        'downscaleShortEdge': downscaleShortEdge,
        'downscaleAlgorithm': downscaleAlgorithm.name,
        'downscaleConcurrency': downscaleConcurrency,
        'downscaleFormat': downscaleFormat.name,
        'downscaleQuality': downscaleQuality,
        'downscaleNativeEngine': downscaleNativeEngine,
        'downscaleZeroReencodeNative': downscaleZeroReencodeNative,
        'downscaleDebug': downscaleDebug,
        'verticalEngine': verticalEngine.name,
        'rememberComicPosition': rememberComicPosition,
        'expSharpenAccel': expSharpenAccel,
        'expSharpenMode': expSharpenMode.name,
        'expHighOrderAccel': expHighOrderAccel,
        'expHighOrderMode': expHighOrderMode.name,
        'expZipInflateAccel': expZipInflateAccel,
        'expZipInflateMode': expZipInflateMode.name,
      };

  factory ComicSettings.fromJson(Map<String, dynamic> json) {
    return ComicSettings(
      verticalDividerPx: ((json['verticalDividerPx'] as num?)?.toInt() ?? 2).clamp(1, 10),
      slideshowSeconds: ((json['slideshowSeconds'] as num?)?.toInt() ?? 5).clamp(1, 60),
      scaleAlgorithm: ComicScaleAlgorithm.fromName(json['scaleAlgorithm'] as String?),
      prefetchPages: ((json['prefetchPages'] as num?)?.toInt() ?? 1).clamp(1, 15),
      cacheSizeMb: ((json['cacheSizeMb'] as num?)?.toInt() ?? 1024).clamp(32, 2048),
      sharpenEnabled: json['sharpenEnabled'] as bool? ?? false,
      sharpenFilter: ComicSharpenFilter.fromName(json['sharpenFilter'] as String?),
      sharpenStrength: ((json['sharpenStrength'] as num?)?.toDouble() ?? 0.6).clamp(0.1, 2.0),
      autoDownscale: json['autoDownscale'] as bool? ?? false,
      downscaleShortEdge: ((json['downscaleShortEdge'] as num?)?.toInt() ?? 1080).clamp(480, 2160),
      downscaleAlgorithm: ComicDownscaleAlgorithm.fromName(json['downscaleAlgorithm'] as String?),
      downscaleConcurrency: ((json['downscaleConcurrency'] as num?)?.toInt() ?? 2).clamp(1, 6),
      downscaleFormat: ComicDownscaleFormat.fromName(json['downscaleFormat'] as String?),
      downscaleQuality: ((json['downscaleQuality'] as num?)?.toInt() ?? 70).clamp(30, 100),
      downscaleNativeEngine: json['downscaleNativeEngine'] as bool? ?? false,
      downscaleZeroReencodeNative: json['downscaleZeroReencodeNative'] as bool? ?? false,
      downscaleDebug: json['downscaleDebug'] as bool? ?? false,
      verticalEngine: ComicVerticalEngine.fromName(json['verticalEngine'] as String?),
      rememberComicPosition: json['rememberComicPosition'] as bool? ?? false,
      expSharpenAccel: json['expSharpenAccel'] as bool? ?? false,
      expSharpenMode: ExpSharpenMode.fromName(json['expSharpenMode'] as String?),
      expHighOrderAccel: json['expHighOrderAccel'] as bool? ?? false,
      expHighOrderMode: ExpHighOrderMode.fromName(json['expHighOrderMode'] as String?),
      expZipInflateAccel: json['expZipInflateAccel'] as bool? ?? false,
      expZipInflateMode: ExpZipInflateMode.fromName(json['expZipInflateMode'] as String?),
    );
  }

  static Future<ComicSettings> load() async {
    final raw = await AppDatabase.instance.getKv(_prefsKey);
    if (raw == null || raw.isEmpty) return const ComicSettings();
    try {
      return ComicSettings.fromJson(jsonDecode(raw) as Map<String, dynamic>);
    } catch (_) {
      return const ComicSettings();
    }
  }

  Future<void> save() async {
    await AppDatabase.instance.setKv(_prefsKey, jsonEncode(toJson()));
  }
}
