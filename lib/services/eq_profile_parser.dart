import 'dart:math' as math;

import 'app_logger.dart';

/// 单个参数化均衡器滤波器定义（对应 EqualizerAPO / RBJ Biquad）。
class EqFilterSpec {
  final String type; // 'PK' | 'LSC' | 'HSC'
  final double freqHz;
  final double gainDb;
  final double q;

  const EqFilterSpec({
    required this.type,
    required this.freqHz,
    required this.gainDb,
    required this.q,
  });

  Map<String, dynamic> toJson() => {
        'type': type,
        'freqHz': freqHz,
        'gainDb': gainDb,
        'q': q,
      };

  factory EqFilterSpec.fromJson(Map<String, dynamic> json) => EqFilterSpec(
        type: (json['type'] as String?) ?? 'PK',
        freqHz: (json['freqHz'] as num?)?.toDouble() ?? 1000.0,
        gainDb: (json['gainDb'] as num?)?.toDouble() ?? 0.0,
        q: (json['q'] as num?)?.toDouble() ?? 1.41,
      );
}

/// 统一的参数化 EQ 配置文件（支持 EqualizerAPO ParametricEq 与 Wavelet GraphicEq）。
class EqProfile {
  final String name;
  final String format; // 'EqualizerAPO' | 'Wavelet'
  final double preampDb;
  final List<EqFilterSpec> filters;

  const EqProfile({
    required this.name,
    required this.format,
    required this.preampDb,
    required this.filters,
  });

  Map<String, dynamic> toJson() => {
        'name': name,
        'format': format,
        'preampDb': preampDb,
        'filters': filters.map((f) => f.toJson()).toList(),
      };

  factory EqProfile.fromJson(Map<String, dynamic> json) {
    final rawFilters = json['filters'];
    final list = <EqFilterSpec>[];
    if (rawFilters is List) {
      for (final f in rawFilters) {
        if (f is Map) {
          list.add(EqFilterSpec.fromJson(Map<String, dynamic>.from(f)));
        }
      }
    }
    return EqProfile(
      name: (json['name'] as String?) ?? 'Imported EQ',
      format: (json['format'] as String?) ?? 'EqualizerAPO',
      preampDb: (json['preampDb'] as num?)?.toDouble() ?? 0.0,
      filters: list,
    );
  }
}

/// 解析 EqualizerAPO ParametricEq 与 Wavelet GraphicEq 文本文件。
class EqProfileParser {
  EqProfileParser._();

  static final RegExp _preampRe = RegExp(
    r'Preamp:\s*([+-]?\d+(?:\.\d+)?)\s*dB',
    caseSensitive: false,
  );
  static final RegExp _filterRe = RegExp(
    r'Filter\s+\d+:\s*(ON|OFF)\s+([A-Z]+)\s+Fc\s+([+-]?\d+(?:\.\d+)?)\s*Hz(?:\s+Gain\s+([+-]?\d+(?:\.\d+)?)\s*dB)?(?:\s+Q\s+([+-]?\d+(?:\.\d+)?))?',
    caseSensitive: false,
  );

  /// 自动识别并解析文本，失败返回 `null`。
  static EqProfile? parse(String rawText, {String name = '自定义 EQ'}) {
    final trimmed = rawText.trim();
    if (trimmed.isEmpty) return null;

    if (trimmed.toLowerCase().contains('graphiceq:')) {
      return _parseWavelet(trimmed, name: name);
    }
    return _parseEqualizerApo(trimmed, name: name);
  }

  static EqProfile? _parseEqualizerApo(String text, {required String name}) {
    double preamp = 0.0;
    final pm = _preampRe.firstMatch(text);
    if (pm != null) {
      preamp = double.tryParse(pm.group(1) ?? '') ?? 0.0;
    }

    final filters = <EqFilterSpec>[];
    for (final line in text.split(RegExp(r'\r?\n'))) {
      final m = _filterRe.firstMatch(line);
      if (m == null) continue;
      final state = (m.group(1) ?? '').toUpperCase();
      if (state != 'ON') continue;
      final rawType = (m.group(2) ?? 'PK').toUpperCase();
      final String normType;
      if (rawType == 'LSC' || rawType == 'LS') {
        normType = 'LSC';
      } else if (rawType == 'HSC' || rawType == 'HS') {
        normType = 'HSC';
      } else {
        normType = 'PK';
      }
      final freq = double.tryParse(m.group(3) ?? '');
      final gain = double.tryParse(m.group(4) ?? '') ?? 0.0;
      final q = double.tryParse(m.group(5) ?? '') ?? (normType == 'PK' ? 1.41 : 0.70);
      if (freq == null || freq <= 0) continue;
      filters.add(EqFilterSpec(
        type: normType,
        freqHz: freq.clamp(10.0, 22000.0),
        gainDb: gain.clamp(-24.0, 24.0),
        q: q.clamp(0.1, 20.0),
      ));
    }

    if (filters.isEmpty && pm == null) return null;
    AppLogger.instance.log(
      'EQ',
      '解析 EqualizerAPO 成功 ($name): preamp=${preamp.toStringAsFixed(2)}dB, filters=${filters.length}',
    );
    return EqProfile(
      name: name,
      format: 'EqualizerAPO',
      preampDb: preamp,
      filters: filters,
    );
  }

  /// 将 Wavelet 的 127 点 GraphicEQ 曲线的对数采样转换为 16 段平滑 Peaking 滤波器级联。
  static EqProfile? _parseWavelet(String text, {required String name}) {
    final idx = text.toLowerCase().indexOf('graphiceq:');
    if (idx < 0) return null;
    final body = text.substring(idx + 'graphiceq:'.length).trim();
    final points = <({double freq, double gain})>[];
    for (final part in body.split(';')) {
      final tokens = part.trim().split(RegExp(r'\s+'));
      if (tokens.length < 2) continue;
      final f = double.tryParse(tokens[0]);
      final g = double.tryParse(tokens[1]);
      if (f != null && g != null && f > 0) {
        points.add((freq: f, gain: g));
      }
    }
    if (points.length < 2) return null;
    points.sort((a, b) => a.freq.compareTo(b.freq));

    // 自动预衰减避免正增益削波
    double maxGain = 0.0;
    for (final pt in points) {
      if (pt.gain > maxGain) maxGain = pt.gain;
    }
    final preamp = maxGain > 0 ? -maxGain : 0.0;

    // 在 25Hz..16kHz 之间取 16 个对数等距中心频点拟合原曲线
    const int bandCount = 16;
    const double minFreq = 25.0;
    const double maxFreq = 16000.0;
    final logMin = math.log(minFreq);
    final logMax = math.log(maxFreq);

    double interpGain(double targetFreq) {
      if (targetFreq <= points.first.freq) return points.first.gain;
      if (targetFreq >= points.last.freq) return points.last.gain;
      for (int i = 0; i < points.length - 1; i++) {
        final a = points[i];
        final b = points[i + 1];
        if (targetFreq >= a.freq && targetFreq <= b.freq) {
          final la = math.log(a.freq);
          final lb = math.log(b.freq);
          final t = (lb - la) > 1e-6 ? (math.log(targetFreq) - la) / (lb - la) : 0.0;
          return a.gain + (b.gain - a.gain) * t;
        }
      }
      return points.last.gain;
    }

    final filters = <EqFilterSpec>[];
    for (int i = 0; i < bandCount; i++) {
      final frac = i / (bandCount - 1);
      final fc = math.exp(logMin + (logMax - logMin) * frac);
      final gain = interpGain(fc).clamp(-24.0, 24.0);
      filters.add(EqFilterSpec(
        type: 'PK',
        freqHz: double.parse(fc.toStringAsFixed(1)),
        gainDb: double.parse(gain.toStringAsFixed(2)),
        q: 1.6,
      ));
    }

    AppLogger.instance.log(
      'EQ',
      '解析 Wavelet GraphicEQ 成功 ($name): 原始点数=${points.length}, 拟合频段=${filters.length}, preamp=${preamp.toStringAsFixed(2)}dB',
    );
    return EqProfile(
      name: name,
      format: 'Wavelet',
      preampDb: preamp,
      filters: filters,
    );
  }
}
