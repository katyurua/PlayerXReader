import 'dart:async';
import 'dart:collection';
import 'dart:math' as math;

import 'package:ffmpeg_kit_flutter_new/ffmpeg_kit.dart';
import 'package:ffmpeg_kit_flutter_new/ffmpeg_session.dart';
import 'package:ffmpeg_kit_flutter_new/return_code.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../models/browser_item.dart';
import '../models/playback_settings.dart';
import 'app_database.dart';
import 'app_logger.dart';
import 'smb_stream_proxy.dart';

class AudioLoudnessScanProgress {
  final bool running;
  final int completed;
  final int total;
  final int succeeded;
  final int skipped;
  final int failed;
  final String currentName;

  const AudioLoudnessScanProgress({
    this.running = false,
    this.completed = 0,
    this.total = 0,
    this.succeeded = 0,
    this.skipped = 0,
    this.failed = 0,
    this.currentName = '',
  });
}

/// 独立的音频响度扫描与增益应用服务（不修改原文件，不破坏哈希校验）。
///
/// 职责：
/// 1. 使用 FFmpeg `ebur128=peak=true` 测量综合响度（LUFS）、真峰值（dBTP）与响度范围（LRA）；
/// 2. 结果按元数据指纹持久化到 SQLite（`audio_loudness` 表）；
/// 3. 批量扫描使用独立并发队列（本地 3 路、SMB/WebDAV 2 路），支持精准取消单个会话；
/// 4. 播放时通过 mpv `@pxr_rg:` 命名音频滤镜零算力应用固定增益或可选 `dynaudnorm` 兜底。

/// Media3 响度增益解析快照，用于应用增益与音频链路详情展示。
class AudioLoudnessAppliedInfo {
  final String cacheKey;
  final bool enabled;
  final AudioLoudnessMode mode;
  final double targetLufs;
  final double? measuredLufs;
  final double? truePeakDbtp;
  final double? lra;
  final double rawGainDb;
  final double appliedGainDb;
  final bool clippingLimited;
  final String source; // 'off' | 'track' | 'album' | 'unscanned'

  const AudioLoudnessAppliedInfo({
    required this.cacheKey,
    required this.enabled,
    required this.mode,
    required this.targetLufs,
    this.measuredLufs,
    this.truePeakDbtp,
    this.lra,
    this.rawGainDb = 0.0,
    this.appliedGainDb = 0.0,
    this.clippingLimited = false,
    required this.source,
  });

  String get modeLabel {
    if (!enabled || mode == AudioLoudnessMode.off) return '已关闭';
    return mode == AudioLoudnessMode.album ? '专辑模式' : '单曲模式';
  }

  String get gainLabel {
    if (appliedGainDb.abs() < 0.01) return '0.00 dB';
    final sign = appliedGainDb > 0 ? '+' : '';
    return '$sign${appliedGainDb.toStringAsFixed(2)} dB';
  }
}

class AudioLoudnessService {
  AudioLoudnessService._();
  static final AudioLoudnessService instance = AudioLoudnessService._();

  static const String _mpvFilterTag = '@pxr_rg:';
  static const int defaultScanConcurrency = 4;

  static final RegExp _reIntegrated = RegExp(
    r'I:\s*([+-]?\d+(?:\.\d+)?)\s*LUFS',
  );
  static final RegExp _rePeak = RegExp(
    r'Peak:\s*([+-]?\d+(?:\.\d+)?)\s*dB(?:FS|TP)',
    caseSensitive: false,
  );
  static final RegExp _reLra = RegExp(
    r'LRA:\s*([+-]?\d+(?:\.\d+)?)\s*LU\b',
  );

  final Map<String, AudioLoudnessRecord> _memCache = {};
  final Set<int> _activeSessionIds = {};
  final Set<String> _inFlightKeys = {};

  final ValueNotifier<AudioLoudnessScanProgress> progress =
      ValueNotifier(const AudioLoudnessScanProgress());
  final ValueNotifier<int> version = ValueNotifier<int>(0);
  final ValueNotifier<AudioLoudnessAppliedInfo?> lastMedia3Applied =
      ValueNotifier<AudioLoudnessAppliedInfo?>(null);

  bool _batchCancelled = false;
  bool _hasManagedFilter = false;
  int _batchToken = 0;

  /// 根据已知文件元数据生成指纹（零网络、零文件读取）。
  static String fingerprintOf(BrowserItem item) {
    final modMs = item.modified?.millisecondsSinceEpoch ?? 0;
    return '${item.size}|$modMs|${item.sourceType.name}|${item.smbServerId ?? ''}|${item.path}';
  }

  /// 生成用于专辑响度聚合的父目录键。
  static String albumKeyOf(BrowserItem item) {
    final dir = item.sourceType == MediaSourceType.local
        ? p.dirname(item.path)
        : p.posix.dirname(item.path);
    return '${item.sourceType.name}|${item.smbServerId ?? ''}|$dir';
  }

  /// 计算应应用的固定增益（dB），可选启用真峰值防削波保护（保留 1.0 dBTP 余量）。
  static double computeGainDb(
    AudioLoudnessRecord record, {
    required double targetLufs,
    bool preventClipping = true,
    double? overrideIntegratedLufs,
  }) {
    final measured = overrideIntegratedLufs ?? record.integratedLufs;
    double gain = targetLufs - measured;
    if (preventClipping && record.truePeakDbtp.isFinite) {
      final maxSafeGain = -record.truePeakDbtp - 1.0;
      if (gain > maxSafeGain) {
        gain = maxSafeGain;
      }
    }
    return gain.clamp(-24.0, 18.0).toDouble();
  }

  /// 读取单曲响度记录并校验元数据指纹。
  Future<AudioLoudnessRecord?> getValid(BrowserItem item) async {
    final key = item.cacheKey;
    final fp = fingerprintOf(item);
    final mem = _memCache[key];
    if (mem != null) {
      return mem.fingerprint == fp ? mem : null;
    }
    try {
      final record = await AppDatabase.instance.getAudioLoudness(key);
      if (record == null || record.fingerprint != fp) {
        return null;
      }
      _memCache[key] = record;
      return record;
    } catch (e) {
      AppLogger.instance.log('LOUDNESS', '读取响度缓存失败(${item.name}): $e');
      return null;
    }
  }

  /// 聚合同一专辑（父目录）已扫描曲目的平均综合响度。
  Future<double?> getAlbumIntegratedLufs(BrowserItem item) async {
    try {
      final rows = await AppDatabase.instance.getAudioLoudnessByAlbum(
        albumKeyOf(item),
      );
      final valid = rows.where((r) => r.integratedLufs.isFinite && r.integratedLufs > -70.0).toList();
      if (valid.isEmpty) return null;
      final sum = valid.fold<double>(0.0, (acc, r) => acc + r.integratedLufs);
      return sum / valid.length;
    } catch (e) {
      AppLogger.instance.log('LOUDNESS', '读取专辑响度均值失败(${item.name}): $e');
      return null;
    }
  }

  /// 解析 FFmpeg `ebur128` 汇总日志中的 I / Peak / LRA。
  static ({double integrated, double truePeak, double lra})? parseEbur128Output(
    String logs,
  ) {
    final iMatches = _reIntegrated.allMatches(logs).toList();
    if (iMatches.isEmpty) return null;
    final integrated = double.tryParse(iMatches.last.group(1) ?? '');
    if (integrated == null || !integrated.isFinite || integrated <= -70.0) {
      return null;
    }

    final pMatches = _rePeak.allMatches(logs).toList();
    final truePeak = pMatches.isNotEmpty
        ? (double.tryParse(pMatches.last.group(1) ?? '') ?? 0.0)
        : 0.0;

    final lMatches = _reLra.allMatches(logs).toList();
    final lra = lMatches.isNotEmpty
        ? (double.tryParse(lMatches.last.group(1) ?? '') ?? 0.0)
        : 0.0;

    return (integrated: integrated, truePeak: truePeak, lra: lra);
  }

  String? _resolveInputUri(BrowserItem item) {
    if (item.sourceType == MediaSourceType.local) {
      return item.path;
    }
    final serverId = item.smbServerId;
    if (serverId == null || serverId.isEmpty) return null;
    return SmbStreamProxy.instance.buildUrl(
      serverId: serverId,
      smbPath: item.path,
      size: item.size,
      isWebDav: item.sourceType == MediaSourceType.webdav,
    );
  }

  /// 直接写入已测量的响度记录（例如由转码单通道 ebur128 测量后落盘）。
  Future<AudioLoudnessRecord> saveMeasuredRecord(
    BrowserItem item, {
    required double integrated,
    required double truePeak,
    required double lra,
  }) async {
    final key = item.cacheKey;
    final record = AudioLoudnessRecord(
      cacheKey: key,
      fingerprint: fingerprintOf(item),
      albumKey: albumKeyOf(item),
      integratedLufs: integrated,
      truePeakDbtp: truePeak,
      lra: lra,
      scannedAtMs: DateTime.now().millisecondsSinceEpoch,
    );
    _memCache[key] = record;
    await AppDatabase.instance.upsertAudioLoudness(record);
    version.value++;
    AppLogger.instance.log(
      'LOUDNESS',
      '写入响度记录: ${item.name} I=${record.integratedLufs.toStringAsFixed(1)} LUFS, '
      'Peak=${record.truePeakDbtp.toStringAsFixed(1)} dBTP, '
      'LRA=${record.lra.toStringAsFixed(1)} LU',
    );
    return record;
  }

  /// 扫描单首音频并写入 SQLite 缓存。
  Future<AudioLoudnessRecord?> scanItem(
    BrowserItem item, {
    bool Function()? isCancelled,
    bool forceRescan = false,
  }) async {
    if (!item.isAudio) return null;
    final key = item.cacheKey;
    if (_inFlightKeys.contains(key)) return null;

    if (!forceRescan) {
      final existing = await getValid(item);
      if (existing != null) return existing;
    }

    final uri = _resolveInputUri(item);
    if (uri == null || uri.isEmpty) {
      AppLogger.instance.log('LOUDNESS', '无法解析音频输入地址: ${item.name}');
      return null;
    }

    if (isCancelled?.call() ?? false) return null;
    _inFlightKeys.add(key);
    final sw = Stopwatch()..start();
    final args = <String>[
      '-hide_banner',
      '-nostdin',
      '-nostats',
      '-loglevel',
      'info',
      '-threads',
      '2',
      '-i',
      uri,
      '-vn',
      '-af',
      'ebur128=peak=true:framelog=quiet',
      '-f',
      'null',
      '-',
    ];
    AppLogger.instance.log('LOUDNESS', '开始扫描单曲: ${item.name} uri=$uri');

    int? trackedSessionId;
    try {
      final completer = Completer<FFmpegSession>();
      final session = await FFmpegKit.executeWithArgumentsAsync(
        args,
        (completedSession) {
          if (!completer.isCompleted) {
            completer.complete(completedSession);
          }
        },
      );
      trackedSessionId = session.getSessionId();
      if (trackedSessionId != null) {
        _activeSessionIds.add(trackedSessionId);
      }

      if (isCancelled?.call() ?? false) {
        if (trackedSessionId != null) {
          unawaited(FFmpegKit.cancel(trackedSessionId).catchError((_) {}));
        }
        return null;
      }

      final done = await completer.future.timeout(
        const Duration(seconds: 90),
        onTimeout: () {
          if (trackedSessionId != null) {
            unawaited(FFmpegKit.cancel(trackedSessionId).catchError((_) {}));
          }
          throw TimeoutException('FFmpeg 响度扫描超时(90s): ${item.name}');
        },
      );
      if (isCancelled?.call() ?? false) return null;

      final rc = await done.getReturnCode();
      final logs = await done.getAllLogsAsString() ?? '';
      if (!ReturnCode.isSuccess(rc)) {
        final tail = logs.length > 600 ? logs.substring(logs.length - 600) : logs;
        AppLogger.instance.log(
          'LOUDNESS',
          '响度扫描失败(${item.name}): rc=${rc?.getValue()}, 耗时=${sw.elapsedMilliseconds}ms, logs=$tail',
        );
        return null;
      }

      final parsed = parseEbur128Output(logs);
      if (parsed == null) {
        final tail = logs.length > 600 ? logs.substring(logs.length - 600) : logs;
        AppLogger.instance.log(
          'LOUDNESS',
          '未解析到 ebur128 响度汇总(${item.name}), 耗时=${sw.elapsedMilliseconds}ms, logsLen=${logs.length}, tail=$tail',
        );
        return null;
      }

      final record = AudioLoudnessRecord(
        cacheKey: key,
        fingerprint: fingerprintOf(item),
        albumKey: albumKeyOf(item),
        integratedLufs: parsed.integrated,
        truePeakDbtp: parsed.truePeak,
        lra: parsed.lra,
        scannedAtMs: DateTime.now().millisecondsSinceEpoch,
      );
      _memCache[key] = record;
      await AppDatabase.instance.upsertAudioLoudness(record);
      version.value++;
      AppLogger.instance.log(
        'LOUDNESS',
        '扫描完成: ${item.name} I=${record.integratedLufs.toStringAsFixed(1)} LUFS, '
        'Peak=${record.truePeakDbtp.toStringAsFixed(1)} dBTP, '
        'LRA=${record.lra.toStringAsFixed(1)} LU (${sw.elapsedMilliseconds}ms)',
      );
      return record;
    } catch (e) {
      AppLogger.instance.log('LOUDNESS', '响度扫描异常(${item.name}): $e');
      return null;
    } finally {
      if (trackedSessionId != null) {
        _activeSessionIds.remove(trackedSessionId);
      }
      _inFlightKeys.remove(key);
    }
  }

  /// 批量扫描一组音频文件（并发数由用户设置决定，默认 4 路）。
  Future<void> scanItems(
    List<BrowserItem> items, {
    bool forceRescan = false,
    int? maxConcurrency,
  }) async {
    final audioItems = items.where((e) => e.isAudio).toList();
    if (audioItems.isEmpty) return;

    final settings = await PlaybackSettings.load();
    final concurrency = (maxConcurrency ?? settings.loudnessScanConcurrency).clamp(1, 8);

    cancelScan();
    final token = ++_batchToken;
    _batchCancelled = false;

    final queue = Queue<BrowserItem>.from(audioItems);

    int completed = 0;
    int succeeded = 0;
    int skipped = 0;
    int failed = 0;
    final total = audioItems.length;

    void emit(String currentName, {bool running = true}) {
      if (token != _batchToken) return;
      progress.value = AudioLoudnessScanProgress(
        running: running,
        completed: completed,
        total: total,
        succeeded: succeeded,
        skipped: skipped,
        failed: failed,
        currentName: currentName,
      );
    }

    emit(audioItems.first.name);
    AppLogger.instance.log(
      'LOUDNESS',
      '开始批量响度扫描: 共 $total 首 (并发=$concurrency)',
    );

    bool cancelled() => _batchCancelled || token != _batchToken;

    Future<void> worker(Queue<BrowserItem> queue) async {
      while (!cancelled() && queue.isNotEmpty) {
        final item = queue.removeFirst();
        emit(item.name);
        if (!forceRescan) {
          final existing = await getValid(item);
          if (existing != null) {
            skipped++;
            completed++;
            emit(item.name);
            continue;
          }
        }
        final result = await scanItem(
          item,
          isCancelled: cancelled,
          forceRescan: forceRescan,
        );
        if (cancelled()) break;
        if (result != null) {
          succeeded++;
        } else {
          failed++;
        }
        completed++;
        emit(item.name);
      }
    }

    final workers = <Future<void>>[];
    final workerCount = math.min(concurrency, queue.length);
    for (int i = 0; i < workerCount; i++) {
      workers.add(worker(queue));
    }
    await Future.wait(workers);

    if (token == _batchToken) {
      AppLogger.instance.log(
        'LOUDNESS',
        '批量响度扫描结束: 完成 $completed/$total (成功 $succeeded, 跳过 $skipped, 失败 $failed, 取消=$_batchCancelled)',
      );
      emit('', running: false);
    }
  }

  /// 取消当前正在进行的批量响度扫描（仅取消响度会话，不影响缩略图/预览）。
  void cancelScan() {
    _batchCancelled = true;
    final ids = List<int>.from(_activeSessionIds);
    for (final id in ids) {
      unawaited(FFmpegKit.cancel(id).catchError((_) {}));
    }
    if (progress.value.running) {
      progress.value = AudioLoudnessScanProgress(
        running: false,
        completed: progress.value.completed,
        total: progress.value.total,
        succeeded: progress.value.succeeded,
        skipped: progress.value.skipped,
        failed: progress.value.failed,
      );
    }
  }

  /// 清空所有响度缓存（内存 + SQLite）。
  Future<void> clearCache() async {
    _memCache.clear();
    await AppDatabase.instance.clearAudioLoudness();
    version.value++;
    AppLogger.instance.log('LOUDNESS', '已清空全部响度缓存');
  }

  /// 将响度增益（或回退 `dynaudnorm`）无侵入地挂载到 mpv `af` 属性中。
  /// 使用 `@pxr_rg:` 命名前缀，不覆盖其他已有音频滤镜，也不干涉用户手势音量。
  Future<void> applyToPlayer(
    dynamic nativePlayer,
    BrowserItem item,
    PlaybackSettings settings,
  ) async {
    if (nativePlayer == null) return;
    if (!item.isAudio ||
        !settings.loudnessEnabled ||
        settings.loudnessMode == AudioLoudnessMode.off) {
      await _setManagedFilter(nativePlayer, null);
      return;
    }

    final record = await getValid(item);
    if (record != null) {
      double? albumLufs;
      if (settings.loudnessMode == AudioLoudnessMode.album) {
        albumLufs = await getAlbumIntegratedLufs(item);
      }
      final gainDb = computeGainDb(
        record,
        targetLufs: settings.loudnessTargetLufs,
        preventClipping: settings.loudnessPreventClipping,
        overrideIntegratedLufs: albumLufs,
      );
      final formatted = gainDb.toStringAsFixed(2);
      await _setManagedFilter(nativePlayer, '${_mpvFilterTag}volume=${formatted}dB');
      AppLogger.instance.log(
        'LOUDNESS',
        '应用增益(${settings.loudnessMode.name}): ${item.name} -> ${formatted}dB '
        '(目标=${settings.loudnessTargetLufs.toStringAsFixed(0)} LUFS, '
        '实测=${(albumLufs ?? record.integratedLufs).toStringAsFixed(1)} LUFS, '
        'Peak=${record.truePeakDbtp.toStringAsFixed(1)} dBTP)',
      );
      return;
    }

    if (settings.loudnessFallbackDynaudnorm) {
      await _setManagedFilter(nativePlayer, '${_mpvFilterTag}dynaudnorm=f=150:g=15');
      AppLogger.instance.log(
        'LOUDNESS',
        '未命中响度缓存，启用 dynaudnorm 动态均衡兜底: ${item.name}',
      );
    } else {
      await _setManagedFilter(nativePlayer, null);
    }

    if (settings.loudnessAutoScanOnPlay && !progress.value.running) {
      unawaited(
        scanItem(item).then((scanned) {
          if (scanned != null) {
            AppLogger.instance.log('LOUDNESS', '后台单曲响度补扫完成: ${item.name}');
          }
        }),
      );
    }
  }


  /// 解析供 Media3 (ExoPlayer) 使用的固定响度增益与完整链路信息。
  Future<AudioLoudnessAppliedInfo> resolveForMedia3(
    BrowserItem item,
    PlaybackSettings settings, {
    bool triggerAutoScan = true,
    bool updateCurrent = true,
  }) async {
    if (!item.isAudio ||
        !settings.loudnessEnabled ||
        settings.loudnessMode == AudioLoudnessMode.off) {
      final info = AudioLoudnessAppliedInfo(
        cacheKey: item.cacheKey,
        enabled: false,
        mode: settings.loudnessMode,
        targetLufs: settings.loudnessTargetLufs,
        source: 'off',
      );
      if (updateCurrent) lastMedia3Applied.value = info;
      return info;
    }

    final record = await getValid(item);
    if (record != null) {
      double? albumLufs;
      if (settings.loudnessMode == AudioLoudnessMode.album) {
        albumLufs = await getAlbumIntegratedLufs(item);
      }
      final measured = albumLufs ?? record.integratedLufs;
      final rawGain = settings.loudnessTargetLufs - measured;
      final appliedGain = computeGainDb(
        record,
        targetLufs: settings.loudnessTargetLufs,
        preventClipping: settings.loudnessPreventClipping,
        overrideIntegratedLufs: albumLufs,
      );
      final clippingLimited =
          settings.loudnessPreventClipping && (rawGain - appliedGain).abs() > 0.05;
      final info = AudioLoudnessAppliedInfo(
        cacheKey: item.cacheKey,
        enabled: true,
        mode: settings.loudnessMode,
        targetLufs: settings.loudnessTargetLufs,
        measuredLufs: measured,
        truePeakDbtp: record.truePeakDbtp,
        lra: record.lra,
        rawGainDb: rawGain,
        appliedGainDb: appliedGain,
        clippingLimited: clippingLimited,
        source: albumLufs != null ? 'album' : 'track',
      );
      if (updateCurrent) lastMedia3Applied.value = info;
      AppLogger.instance.log(
        'LOUDNESS',
        'Media3 响度增益解析(${info.source}): ${item.name} -> ${info.gainLabel} '
        '(目标=${settings.loudnessTargetLufs.toStringAsFixed(0)} LUFS, '
        '实测=${measured.toStringAsFixed(1)} LUFS, '
        'Peak=${record.truePeakDbtp.toStringAsFixed(1)} dBTP, '
        '防削波限制=$clippingLimited)',
      );
      return info;
    }

    final info = AudioLoudnessAppliedInfo(
      cacheKey: item.cacheKey,
      enabled: true,
      mode: settings.loudnessMode,
      targetLufs: settings.loudnessTargetLufs,
      source: 'unscanned',
    );
    if (updateCurrent) lastMedia3Applied.value = info;

    if (triggerAutoScan && settings.loudnessAutoScanOnPlay && !progress.value.running) {
      unawaited(
        scanItem(item).then((scanned) {
          if (scanned != null) {
            AppLogger.instance.log('LOUDNESS', 'Media3 后台单曲响度补扫完成: ${item.name}');
          }
        }),
      );
    }
    return info;
  }

  /// 供文件浏览器展示用：按当前模式返回单曲响度或专辑平均响度文案（未扫描返回 null）。
  Future<String?> getDisplayLoudnessLabel(BrowserItem item) async {
    if (!item.isAudio) return null;
    final settings = await PlaybackSettings.load();
    if (settings.loudnessMode == AudioLoudnessMode.album) {
      final albumLufs = await getAlbumIntegratedLufs(item);
      if (albumLufs != null && albumLufs.isFinite) {
        return '${albumLufs.toStringAsFixed(1)} LUFS';
      }
      return null;
    }
    final record = await getValid(item);
    if (record == null) return null;
    return '${record.integratedLufs.toStringAsFixed(1)} LUFS';
  }

  /// 通知浏览器刷新响度展示（例如切换单曲/专辑模式后）。
  void notifyDisplayChanged() {
    version.value++;
  }

  Future<void> _setManagedFilter(dynamic nativePlayer, String? filterEntry) async {
    if ((filterEntry == null || filterEntry.isEmpty) && !_hasManagedFilter) {
      return;
    }
    try {
      String current = '';
      try {
        current = (await nativePlayer.getProperty('af')) as String? ?? '';
      } catch (_) {
        current = '';
      }
      final parts = current
          .split(',')
          .map((e) => e.trim())
          .where((e) => e.isNotEmpty && !e.startsWith(_mpvFilterTag))
          .toList();
      if (filterEntry != null && filterEntry.isNotEmpty) {
        parts.add(filterEntry);
      }
      await nativePlayer.setProperty('af', parts.join(','));
      _hasManagedFilter = filterEntry != null && filterEntry.isNotEmpty;
    } catch (e) {
      AppLogger.instance.log('LOUDNESS', '更新 mpv 响度滤镜失败: $e');
    }
  }
}
