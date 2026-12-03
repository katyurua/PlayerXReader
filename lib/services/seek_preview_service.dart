import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffmpeg_kit_flutter_new/ffmpeg_kit.dart';
import 'package:ffmpeg_kit_flutter_new/return_code.dart';
import 'package:media_kit/media_kit.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../models/browser_item.dart';
import '../models/playback_settings.dart';
import 'app_logger.dart';
import 'smb_stream_proxy.dart';

/// 进度条拖动预览服务（低耦合封装模式 1 与模式 2 的后台预生成/预缓冲）。
///
/// 采样规则（模式 1 与模式 2 共用）：
/// - 视频时长 `<= 1000` 秒：每 1 秒取 1 帧（最多 1000 帧）
/// - 视频时长 `> 1000` 秒：均分 1000 帧（`intervalSec = durationSec / 1000.0`），总帧数严格不超过 1000 帧。
class SeekPreviewService {
  SeekPreviewService._();

  static final SeekPreviewService instance = SeekPreviewService._();

  static const int maxFrames = 1000;

  int _sessionId = 0;
  bool _running = false;
  bool _pausedForBuffering = false;

  double _intervalSec = 1.0;
  int _totalFrames = 0;
  int _durationMs = 0;
  final Map<int, Uint8List> _memFrames = {};

  Player? _mpvPrewarmPlayer;

  int get totalFrames => _totalFrames;
  double get intervalSec => _intervalSec;
  int get cachedCount => _memFrames.length;

  void setBufferingPaused(bool paused) {
    _pausedForBuffering = paused;
  }

  /// 将任意时间点（毫秒）对齐到采样网格索引与对应时间戳（毫秒）。
  int indexForPositionMs(int positionMs) {
    if (_totalFrames <= 1 || _durationMs <= 0 || _intervalSec <= 0) return 0;
    final sec = (positionMs / 1000.0).clamp(0.0, _durationMs / 1000.0);
    return (sec / _intervalSec).round().clamp(0, _totalFrames - 1);
  }

  int timestampMsForIndex(int index) {
    if (_totalFrames <= 0) return 0;
    final clamped = index.clamp(0, _totalFrames - 1);
    return (clamped * _intervalSec * 1000.0).round().clamp(0, _durationMs);
  }

  /// 模式 2：从纯内存缓存中获取最接近目标时间点的 240p 预览图。
  Uint8List? getFrameForPositionMs(int positionMs) {
    if (_memFrames.isEmpty) return null;
    final targetIdx = indexForPositionMs(positionMs);
    final exact = _memFrames[targetIdx];
    if (exact != null) return exact;

    // 若目标帧尚未抽取完成，向前后搜索已就绪的最近帧
    int bestIdx = -1;
    int bestDist = maxFrames + 1;
    for (final k in _memFrames.keys) {
      final d = (k - targetIdx).abs();
      if (d < bestDist) {
        bestDist = d;
        bestIdx = k;
        if (d <= 1) break;
      }
    }
    return bestIdx >= 0 ? _memFrames[bestIdx] : null;
  }

  /// 计算当前视频的采样参数（不超过 1000 帧）。
  void _configureSchedule(int durationMs) {
    _durationMs = durationMs;
    final durSec = durationMs / 1000.0;
    if (durSec <= 0) {
      _totalFrames = 0;
      _intervalSec = 1.0;
      return;
    }
    if (durSec <= maxFrames) {
      _intervalSec = 1.0;
      _totalFrames = durSec.floor().clamp(1, maxFrames);
    } else {
      _intervalSec = durSec / maxFrames;
      _totalFrames = maxFrames;
    }
  }

  /// 构建从当前播放位置附近优先、再向全片扩散的抽帧索引序列。
  List<int> _buildPriorityOrder(int startPositionMs) {
    if (_totalFrames <= 0) return const [];
    final center = indexForPositionMs(startPositionMs);
    final order = <int>[];
    final added = List<bool>.filled(_totalFrames, false);
    for (int delta = 0; delta < _totalFrames; delta++) {
      final fwd = center + delta;
      if (fwd < _totalFrames && !added[fwd]) {
        added[fwd] = true;
        order.add(fwd);
      }
      if (delta > 0) {
        final bwd = center - delta;
        if (bwd >= 0 && !added[bwd]) {
          added[bwd] = true;
          order.add(bwd);
        }
      }
    }
    return order;
  }

  /// 启动后台预生成（模式 2 使用 FFmpeg 抽 240p 存入内存；模式 1 使用独立 mpv 实例提前缓冲关键帧区块）。
  Future<void> startForVideo({
    required BrowserItem item,
    required String uri,
    required int durationMs,
    required SeekPreviewMode mode,
    int startPositionMs = 0,
  }) async {
    await stopAndClear();
    if (!item.isVideo || mode == SeekPreviewMode.off || durationMs <= 2000) {
      return;
    }

    final sid = ++_sessionId;
    _running = true;
    _configureSchedule(durationMs);
    final order = _buildPriorityOrder(startPositionMs);

    AppLogger.instance.log(
      'PREVIEW',
      '启动后台预览(${mode.name}): ${item.name}, 总帧数=$_totalFrames, 间隔=${_intervalSec.toStringAsFixed(2)}s',
    );

    // 延迟 3.5 秒启动，确保起播与首段缓冲不被抢占
    await Future.delayed(const Duration(milliseconds: 3500));
    if (sid != _sessionId || !_running) return;

    if (mode == SeekPreviewMode.floatingThumb) {
      await _runFfmpegMemoryPreload(sid, item, uri, order);
    } else if (mode == SeekPreviewMode.liveKeyframe) {
      await _runMpvKeyframePrebuffer(sid, uri, order);
    }
  }

  Future<void> _runFfmpegMemoryPreload(
    int sid,
    BrowserItem item,
    String uri,
    List<int> order,
  ) async {
    final String src = item.sourceType == MediaSourceType.local
        ? item.path
        : SmbStreamProxy.instance.buildUrl(
            serverId: item.smbServerId!,
            smbPath: item.path,
            size: item.size,
            isPreview: true,
            isWebDav: item.sourceType == MediaSourceType.webdav,
          );

    final tmp = await getTemporaryDirectory();
    final outPath = p.join(tmp.path, '_pxr_seek_preview_tmp.jpg');
    final outFile = File(outPath);

    try {
      for (final idx in order) {
        if (sid != _sessionId || !_running) break;
        while (_pausedForBuffering && sid == _sessionId && _running) {
          await Future.delayed(const Duration(milliseconds: 250));
        }
        if (sid != _sessionId || !_running) break;

        final sec = (idx * _intervalSec);
        if (await outFile.exists()) {
          await outFile.delete().catchError((_) => outFile);
        }

        // 最小开销 FFmpeg 参数：输入端快跳关键帧 + 仅关键帧解码 + 单线程 + 快速双线性 240p
        final args = <String>[
          '-hide_banner',
          '-loglevel', 'error',
          '-threads', '1',
          '-probesize', '65536',
          '-analyzeduration', '100000',
          '-reinit_filter', '0',
          '-skip_frame', 'nokey',
          if (sec > 0.2) ...['-ss', sec.toStringAsFixed(2)],
          '-i', src,
          '-an', '-sn', '-dn',
          '-frames:v', '1',
          '-vf', 'scale=-2:240:flags=fast_bilinear,format=yuv420p',
          '-strict', 'unofficial',
          '-q:v', '6',
          '-y',
          outPath,
        ];

        final session = await FFmpegKit.executeWithArguments(args);
        if (sid != _sessionId || !_running) break;
        final rc = await session.getReturnCode();
        if (ReturnCode.isSuccess(rc) && await outFile.exists()) {
          final bytes = await outFile.readAsBytes();
          if (bytes.length > 300) {
            _memFrames[idx] = bytes;
          }
        }
        // 让出 CPU 与网络时间片，避免影响主播放器缓冲
        await Future.delayed(const Duration(milliseconds: 100));
      }
    } catch (e) {
      AppLogger.instance.log('PREVIEW', 'FFmpeg 预生成异常(${item.name}): $e');
    } finally {
      if (await outFile.exists()) {
        await outFile.delete().catchError((_) => outFile);
      }
      if (sid == _sessionId) {
        AppLogger.instance.log(
          'PREVIEW',
          '预览抽帧结束: ${item.name}, 已缓存 ${_memFrames.length}/$_totalFrames 帧',
        );
      }
    }
  }

  Future<void> _runMpvKeyframePrebuffer(
    int sid,
    String uri,
    List<int> order,
  ) async {
    Player? prePlayer;
    try {
      prePlayer = Player(
        configuration: const PlayerConfiguration(
          bufferSize: 8 * 1024 * 1024,
        ),
      );
      _mpvPrewarmPlayer = prePlayer;

      if (prePlayer.platform is NativePlayer) {
        final native = prePlayer.platform as NativePlayer;
        await native.setProperty('vo', 'null');
        await native.setProperty('ao', 'null');
        await native.setProperty('hwdec', 'no');
        await native.setProperty('hr-seek', 'no');
        await native.setProperty('demuxer-seekable-cache', 'yes');
        await native.setProperty('demuxer-max-bytes', '${4 * 1024 * 1024}');
        await native.setProperty('cache-secs', '2');
        await native.setProperty('aid', 'no');
        await native.setProperty('sid', 'no');
      }

      await prePlayer.open(Media(uri), play: false);
      await prePlayer.stream.duration
          .firstWhere((d) => d > Duration.zero)
          .timeout(const Duration(seconds: 6));

      for (final idx in order) {
        if (sid != _sessionId || !_running) break;
        while (_pausedForBuffering && sid == _sessionId && _running) {
          await Future.delayed(const Duration(milliseconds: 250));
        }
        if (sid != _sessionId || !_running) break;

        final target = Duration(milliseconds: timestampMsForIndex(idx));
        await prePlayer.seek(target);
        try {
          await prePlayer.stream.buffering
              .firstWhere((b) => !b)
              .timeout(const Duration(milliseconds: 450));
        } catch (_) {}
        await Future.delayed(const Duration(milliseconds: 120));
      }
    } catch (_) {
    } finally {
      if (_mpvPrewarmPlayer == prePlayer) {
        _mpvPrewarmPlayer = null;
      }
      await prePlayer?.dispose().catchError((_) {});
    }
  }

  Future<void> stopAndClear() async {
    _sessionId++;
    _running = false;
    _pausedForBuffering = false;
    _memFrames.clear();
    _totalFrames = 0;
    final p = _mpvPrewarmPlayer;
    _mpvPrewarmPlayer = null;
    if (p != null) {
      await p.dispose().catchError((_) {});
    }
  }
}
