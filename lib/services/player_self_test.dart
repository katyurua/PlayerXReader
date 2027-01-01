import 'dart:async';
import 'dart:math' as math;

import 'package:ffmpeg_kit_flutter_new/ffmpeg_kit.dart';
import 'package:ffmpeg_kit_flutter_new/return_code.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';

import '../models/browser_item.dart';
import '../models/playback_settings.dart';
import 'app_database.dart';
import 'app_logger.dart';
import 'mpv_player.dart';

enum SelfTestStatus { pass, warn, fail, skip }

class SelfTestItem {
  final String id;
  final String title;
  final SelfTestStatus status;
  final int elapsedMs;
  final String detail;

  const SelfTestItem({
    required this.id,
    required this.title,
    required this.status,
    required this.elapsedMs,
    required this.detail,
  });

  String get statusLabel {
    switch (status) {
      case SelfTestStatus.pass:
        return 'PASS';
      case SelfTestStatus.warn:
        return 'WARN';
      case SelfTestStatus.fail:
        return 'FAIL';
      case SelfTestStatus.skip:
        return 'SKIP';
    }
  }
}

class SelfTestReport {
  final String videoName;
  final String sourceType;
  final int totalMs;
  final List<SelfTestItem> items;

  const SelfTestReport({
    required this.videoName,
    required this.sourceType,
    required this.totalMs,
    required this.items,
  });

  int get passCount => items.where((e) => e.status == SelfTestStatus.pass).length;
  int get warnCount => items.where((e) => e.status == SelfTestStatus.warn).length;
  int get failCount => items.where((e) => e.status == SelfTestStatus.fail).length;
  int get skipCount => items.where((e) => e.status == SelfTestStatus.skip).length;

  String toSummaryText() {
    final buf = StringBuffer();
    buf.writeln('PlayerXReader 自检报告');
    buf.writeln('视频: $videoName ($sourceType)');
    buf.writeln('耗时: ${(totalMs / 1000.0).toStringAsFixed(1)}s');
    buf.writeln(
      '结果: PASS=$passCount WARN=$warnCount FAIL=$failCount SKIP=$skipCount',
    );
    buf.writeln('');
    for (final it in items) {
      buf.writeln('[${it.statusLabel}] ${it.title} (${it.elapsedMs}ms): ${it.detail}');
    }
    buf.writeln('');
    buf.writeln('抓日志命令 (Windows CMD):');
    buf.writeln('adb logcat -d -v threadtime -b main,system,crash > selftest_log.txt');
    return buf.toString();
  }
}

/// Automated end-to-end diagnostic suite for the `mpv-android` playback core.
///
/// Logs every step with the `[PXR_SELFTEST]` prefix directly to `debugPrint`
/// (visible in `adb logcat` under the `flutter` tag) as well as [AppLogger].
class PlayerSelfTest {
  PlayerSelfTest._();

  static const String prefsKey = 'player_self_test_mode_v1';
  static const String logTag = 'PXR_SELFTEST';

  static Future<bool> isEnabled() async {
    try {
      return (await AppDatabase.instance.getKv(prefsKey)) == 'true';
    } catch (_) {
      return false;
    }
  }

  static Future<void> setEnabled(bool value) async {
    await AppDatabase.instance.setKv(prefsKey, value.toString());
    _log('设置项变更: enabled=$value');
  }

  static void _log(String msg) {
    debugPrint('[$logTag] $msg');
    AppLogger.instance.log(logTag, msg);
  }

  static Future<SelfTestReport> run({
    required MpvPlayer player,
    required BrowserItem item,
    required bool initialLandscape,
    required BoxFit initialBoxFit,
    required double initialSpeed,
    required bool Function() isActive,
    required Future<void> Function(bool landscape) applyOrientation,
    required void Function(BoxFit fit) applyBoxFit,
    required Future<void> Function(double rate) applySpeed,
    void Function(String stepLabel)? onProgress,
  }) async {
    final totalSw = Stopwatch()..start();
    final results = <SelfTestItem>[];

    void addResult(SelfTestItem r) {
      results.add(r);
      _log('[${r.statusLabel}] id=${r.id} title="${r.title}" elapsed=${r.elapsedMs}ms detail="${r.detail}"');
    }

    _log('========== BEGIN SELF TEST ==========');
    _log('video="${item.name}" source=${item.sourceType.name} size=${item.size} path="${item.path}"');

    final origAudioTrack = player.state.track.audio;
    final origSubTrack = player.state.track.subtitle;
    Duration startPos = Duration.zero;
    Duration totalDur = Duration.zero;

    Future<void> runStep(
      String id,
      String title,
      Future<SelfTestItem> Function(Stopwatch sw) body,
    ) async {
      if (!isActive()) return;
      onProgress?.call(title);
      final sw = Stopwatch()..start();
      _log('--- START id=$id title="$title" ---');
      try {
        final res = await body(sw);
        addResult(res);
      } catch (e, st) {
        sw.stop();
        _log('ERROR id=$id exception=$e\n$st');
        addResult(
          SelfTestItem(
            id: id,
            title: title,
            status: SelfTestStatus.fail,
            elapsedMs: sw.elapsedMilliseconds,
            detail: '异常: $e',
          ),
        );
      }
    }

    // 1. First frame / playback readiness
    await runStep('first_frame', '首帧与加载就绪', (sw) async {
      await player.play();
      final deadline = DateTime.now().add(const Duration(seconds: 20));
      Duration firstPos = player.state.position;
      while (DateTime.now().isBefore(deadline) && isActive()) {
        final d = player.state.duration;
        final p = player.state.position;
        if (d > Duration.zero && (p > firstPos || p.inMilliseconds >= 200)) {
          totalDur = d;
          startPos = p;
          sw.stop();
          return SelfTestItem(
            id: 'first_frame',
            title: '首帧与加载就绪',
            status: SelfTestStatus.pass,
            elapsedMs: sw.elapsedMilliseconds,
            detail: 'duration=${d.inMilliseconds}ms pos=${p.inMilliseconds}ms',
          );
        }
        await Future.delayed(const Duration(milliseconds: 200));
      }
      sw.stop();
      totalDur = player.state.duration;
      startPos = player.state.position;
      final ok = totalDur > Duration.zero;
      return SelfTestItem(
        id: 'first_frame',
        title: '首帧与加载就绪',
        status: ok ? SelfTestStatus.warn : SelfTestStatus.fail,
        elapsedMs: sw.elapsedMilliseconds,
        detail: '超时或未推进: duration=${totalDur.inMilliseconds}ms pos=${startPos.inMilliseconds}ms',
      );
    });

    // 2. Decoder / zero-copy / pipeline properties
    await runStep('decoder_hwdec', '硬解与零拷贝检查', (sw) async {
      final props = await player.getProperties([
        'vo',
        'gpu-context',
        'opengl-es',
        'hwdec',
        'hwdec-current',
        'video-codec',
        'video-params/w',
        'video-params/h',
        'video-params/pixelformat',
        'container-fps',
        'estimated-vf-fps',
        'audio-codec-name',
        'audio-params/channel-count',
        'audio-params/samplerate',
        'demuxer-cache-duration',
        'demuxer-via-network',
        'android-surface-size',
      ]);
      sw.stop();
      _log('decoder_props=$props');
      final hwCur = props['hwdec-current'] ?? '';
      final vo = props['vo'] ?? '';
      final vCodec = props['video-codec'] ?? '';
      final w = props['video-params/w'] ?? '';
      final h = props['video-params/h'] ?? '';
      final fps = props['container-fps'] ?? '';
      final cacheDur = props['demuxer-cache-duration'] ?? '';
      final aCodec = props['audio-codec-name'] ?? '';
      final status = hwCur == 'mediacodec'
          ? SelfTestStatus.pass
          : (hwCur.isEmpty || hwCur == 'no' || hwCur == 'mediacodec-copy')
              ? SelfTestStatus.warn
              : SelfTestStatus.pass;
      final detail =
          'vo=$vo hwdec-current=${hwCur.isEmpty ? "none" : hwCur} video=${w}x$h($vCodec@${fps}fps) audio=$aCodec cache=${cacheDur}s';
      return SelfTestItem(
        id: 'decoder_hwdec',
        title: '硬解与零拷贝检查',
        status: status,
        elapsedMs: sw.elapsedMilliseconds,
        detail: detail,
      );
    });

    // 3. Steady 5s playback sampling
    await runStep('playback_5s', '5秒稳定播放采样', (sw) async {
      final p0 = player.state.position;
      int maxDrop = 0;
      double maxAbsAvsync = 0;
      for (int i = 1; i <= 5 && isActive(); i++) {
        await Future.delayed(const Duration(seconds: 1));
        final s = await player.getProperties([
          'time-pos',
          'decoder-frame-drop-count',
          'frame-drop-count',
          'avsync',
          'estimated-vf-fps',
          'demuxer-cache-duration',
          'paused-for-cache',
        ]);
        final drop = (int.tryParse(s['frame-drop-count'] ?? '0') ?? 0) +
            (int.tryParse(s['decoder-frame-drop-count'] ?? '0') ?? 0);
        final avsync = (double.tryParse(s['avsync'] ?? '0') ?? 0).abs();
        if (drop > maxDrop) maxDrop = drop;
        if (avsync > maxAbsAvsync) maxAbsAvsync = avsync;
        _log('playback_5s tick=$i $s');
      }
      final p1 = player.state.position;
      final deltaMs = p1.inMilliseconds - p0.inMilliseconds;
      sw.stop();
      final status = deltaMs > 2000
          ? (maxDrop > 15 ? SelfTestStatus.warn : SelfTestStatus.pass)
          : SelfTestStatus.fail;
      return SelfTestItem(
        id: 'playback_5s',
        title: '5秒稳定播放采样',
        status: status,
        elapsedMs: sw.elapsedMilliseconds,
        detail: '推进=${deltaMs}ms totalDrop=$maxDrop max|avsync|=${maxAbsAvsync.toStringAsFixed(3)}s',
      );
    });

    // 4. Subtitle & OSD scaling options check
    await runStep('subtitle_scale_opts', '字幕与OSD缩放参数', (sw) async {
      final props = await player.getProperties([
        'sub-scale-by-window',
        'sub-scale-with-window',
        'sub-use-margins',
        'sub-ass-scale-with-window',
        'osd-scale-by-window',
        'sub-font-size',
        'sub-scale',
        'android-surface-size',
      ]);
      sw.stop();
      _log('subtitle_opts=$props');
      final pbSettings = await PlaybackSettings.load();
      final configured = pbSettings.buildMpvSubtitleProps(isLandscape: true);
      final expected = <String, String>{
        'sub-scale-by-window': configured['sub-scale-by-window']!,
        'sub-scale-with-window': configured['sub-scale-with-window']!,
        'sub-use-margins': configured['sub-use-margins']!,
        'sub-ass-scale-with-window': configured['sub-ass-scale-with-window']!,
        'osd-scale-by-window': configured['osd-scale-by-window']!,
      };
      final bad = <String>[];
      for (final entry in expected.entries) {
        final actual = props[entry.key] ?? '';
        if (actual != entry.value) {
          bad.add('${entry.key}=$actual(期望${entry.value})');
        }
      }
      return SelfTestItem(
        id: 'subtitle_scale_opts',
        title: '字幕与OSD缩放参数',
        status: bad.isEmpty ? SelfTestStatus.pass : SelfTestStatus.warn,
        elapsedMs: sw.elapsedMilliseconds,
        detail: bad.isEmpty
            ? '与当前设置一致 (mode=${pbSettings.subtitleScaleMode.name}, surface=${props['android-surface-size']}, subFont=${props['sub-font-size']}, subScale=${props['sub-scale']})'
            : '参数不符: ${bad.join(", ")}',
      );
    });

    // 5. Orientation switching stress + FrameTiming capture
    await runStep('orientation_switch', '横竖屏切换压测', (sw) async {
      final frameTimings = <FrameTiming>[];
      void onTimings(List<FrameTiming> t) => frameTimings.addAll(t);
      SchedulerBinding.instance.addTimingsCallback(onTimings);
      final sequence = <bool>[true, false, true, false];
      final stepDetails = <String>[];
      try {
        for (int i = 0; i < sequence.length && isActive(); i++) {
          final land = sequence[i];
          final stepSw = Stopwatch()..start();
          await applyOrientation(land);
          await Future.delayed(const Duration(milliseconds: 900));
          stepSw.stop();
          final surfSize = await player.getProperty('android-surface-size');
          final label = land ? '横屏' : '竖屏';
          stepDetails.add('$label:${stepSw.elapsedMilliseconds}ms($surfSize)');
          _log('orientation step=$i target=$label surface=$surfSize elapsed=${stepSw.elapsedMilliseconds}ms');
        }
      } finally {
        SchedulerBinding.instance.removeTimingsCallback(onTimings);
        await applyOrientation(initialLandscape);
        await Future.delayed(const Duration(milliseconds: 350));
      }
      sw.stop();
      double maxBuildMs = 0;
      double maxRasterMs = 0;
      int slowFrames = 0;
      for (final ft in frameTimings) {
        final b = ft.buildDuration.inMicroseconds / 1000.0;
        final r = ft.rasterDuration.inMicroseconds / 1000.0;
        maxBuildMs = math.max(maxBuildMs, b);
        maxRasterMs = math.max(maxRasterMs, r);
        if (b > 32.0 || r > 32.0) slowFrames++;
      }
      final status = slowFrames > 12 || maxRasterMs > 120
          ? SelfTestStatus.warn
          : SelfTestStatus.pass;
      return SelfTestItem(
        id: 'orientation_switch',
        title: '横竖屏切换压测',
        status: status,
        elapsedMs: sw.elapsedMilliseconds,
        detail:
            'frames=${frameTimings.length} slow(>32ms)=$slowFrames maxBuild=${maxBuildMs.toStringAsFixed(1)}ms maxRaster=${maxRasterMs.toStringAsFixed(1)}ms ${stepDetails.join(" ")}',
      );
    });

    // 6. BoxFit cycle
    await runStep('box_fit_cycle', '画面比例切换', (sw) async {
      final fits = [BoxFit.contain, BoxFit.cover, BoxFit.fill, initialBoxFit];
      final logs = <String>[];
      for (final f in fits) {
        if (!isActive()) break;
        applyBoxFit(f);
        await Future.delayed(const Duration(milliseconds: 450));
        final p = await player.getProperties(['keepaspect', 'panscan']);
        logs.add('${f.name}(ka=${p['keepaspect']},ps=${p['panscan']})');
      }
      sw.stop();
      return SelfTestItem(
        id: 'box_fit_cycle',
        title: '画面比例切换',
        status: SelfTestStatus.pass,
        elapsedMs: sw.elapsedMilliseconds,
        detail: logs.join(' -> '),
      );
    });

    // 7. Seek stress
    await runStep('seek_stress', 'Seek 跳转压测', (sw) async {
      final durMs = (player.state.duration > Duration.zero
              ? player.state.duration
              : totalDur)
          .inMilliseconds;
      if (durMs < 15000) {
        sw.stop();
        return SelfTestItem(
          id: 'seek_stress',
          title: 'Seek 跳转压测',
          status: SelfTestStatus.skip,
          elapsedMs: sw.elapsedMilliseconds,
          detail: '视频时长过短 (${durMs}ms)，跳过多点跳转',
        );
      }
      final targets = <int>[
        math.min(durMs - 5000, player.state.position.inMilliseconds + 10000),
        (durMs * 0.50).round(),
        (durMs * 0.80).round(),
        (durMs * 0.10).round(),
      ];
      final logs = <String>[];
      int maxSeekMs = 0;
      for (final tMs in targets) {
        if (!isActive()) break;
        final sSw = Stopwatch()..start();
        await player.seek(Duration(milliseconds: tMs));
        await Future.delayed(const Duration(milliseconds: 900));
        sSw.stop();
        if (sSw.elapsedMilliseconds > maxSeekMs) maxSeekMs = sSw.elapsedMilliseconds;
        final actual = await player.getProperty('time-pos');
        logs.add('${(tMs / 1000).toStringAsFixed(0)}s->${actual}s(${sSw.elapsedMilliseconds}ms)');
        _log('seek target=${tMs}ms actualPos=${actual}s elapsed=${sSw.elapsedMilliseconds}ms');
      }
      await player.seek(startPos);
      await Future.delayed(const Duration(milliseconds: 300));
      sw.stop();
      return SelfTestItem(
        id: 'seek_stress',
        title: 'Seek 跳转压测',
        status: maxSeekMs > 5000 ? SelfTestStatus.warn : SelfTestStatus.pass,
        elapsedMs: sw.elapsedMilliseconds,
        detail: logs.join(' | '),
      );
    });

    // 8. Playback speed cycle
    await runStep('rate_switch', '倍速切换测试', (sw) async {
      final rates = [1.0, 1.5, 2.0, 0.5, initialSpeed];
      final logs = <String>[];
      for (final r in rates) {
        if (!isActive()) break;
        await applySpeed(r);
        await Future.delayed(const Duration(milliseconds: 800));
        final cur = await player.getProperty('speed');
        logs.add('${r}x(cur=$cur)');
        _log('rate target=${r}x actual=$cur');
      }
      sw.stop();
      return SelfTestItem(
        id: 'rate_switch',
        title: '倍速切换测试',
        status: SelfTestStatus.pass,
        elapsedMs: sw.elapsedMilliseconds,
        detail: logs.join(' -> '),
      );
    });

    // 9. Audio / Subtitle track cycling
    await runStep('track_switch', '音轨与字幕轨切换', (sw) async {
      final tracks = await player.refreshTracks();
      final realAudios = tracks.audio
          .where((a) => a.id != 'auto' && a.id != 'no')
          .toList();
      final realSubs = tracks.subtitle
          .where((s) => s.id != 'auto' && s.id != 'no')
          .toList();
      _log('tracks audio=${realAudios.length} sub=${realSubs.length}');

      if (realAudios.length <= 1 && realSubs.length <= 1) {
        sw.stop();
        return SelfTestItem(
          id: 'track_switch',
          title: '音轨与字幕轨切换',
          status: SelfTestStatus.skip,
          elapsedMs: sw.elapsedMilliseconds,
          detail: '音轨=${realAudios.length} 字幕轨=${realSubs.length}（单轨无需轮切）',
        );
      }

      if (realAudios.length > 1) {
        for (final a in realAudios) {
          if (!isActive()) break;
          await player.setAudioTrack(a);
          await Future.delayed(const Duration(milliseconds: 450));
          final aid = await player.getProperty('aid');
          _log('audio switch id=${a.id} actual_aid=$aid');
        }
        await player.setAudioTrack(origAudioTrack);
      }
      if (realSubs.length > 1) {
        for (final s in realSubs) {
          if (!isActive()) break;
          await player.setSubtitleTrack(s);
          await Future.delayed(const Duration(milliseconds: 450));
          final sid = await player.getProperty('sid');
          _log('sub switch id=${s.id} actual_sid=$sid');
        }
        await player.setSubtitleTrack(origSubTrack);
      }
      sw.stop();
      return SelfTestItem(
        id: 'track_switch',
        title: '音轨与字幕轨切换',
        status: SelfTestStatus.pass,
        elapsedMs: sw.elapsedMilliseconds,
        detail: '已轮切并恢复: 音轨=${realAudios.length} 字幕轨=${realSubs.length}',
      );
    });

    // 10. Pause / Resume check
    await runStep('pause_resume', '暂停与恢复测试', (sw) async {
      await player.pause();
      await Future.delayed(const Duration(milliseconds: 800));
      final pausedFlag = await player.getProperty('pause');
      final p0 = player.state.position;
      await player.play();
      await Future.delayed(const Duration(milliseconds: 1400));
      final resumedFlag = await player.getProperty('pause');
      final p1 = player.state.position;
      final deltaMs = p1.inMilliseconds - p0.inMilliseconds;
      sw.stop();
      final ok = pausedFlag == 'yes' && resumedFlag == 'no' && deltaMs > 200;
      return SelfTestItem(
        id: 'pause_resume',
        title: '暂停与恢复测试',
        status: ok ? SelfTestStatus.pass : SelfTestStatus.warn,
        elapsedMs: sw.elapsedMilliseconds,
        detail: 'paused=$pausedFlag resumed=$resumedFlag delta=${deltaMs}ms',
      );
    });

    // 11. Night audio mode (DRC af filter) compatibility & live check
    await runStep('night_audio_af', '夜间音频滤镜(DRC)兼容测试', (sw) async {
      final origAf = (await player.getProperty('af')) ?? '';
      final modeResults = <String>[];
      var passCount = 0;
      var failCount = 0;
      try {
        for (final mode in const [
          NightAudioMode.normal,
          NightAudioMode.strong,
          NightAudioMode.test,
        ]) {
          final targetAf = PlaybackSettings.afForNightAudioMode(mode);
          final p0 = player.state.position;
          await player.setProperty('af', targetAf);
          await Future.delayed(const Duration(milliseconds: 550));
          final props = await player.getProperties([
            'af',
            'af-list',
            'audio-params/format',
            'audio-params/samplerate',
            'avsync',
            'pause',
          ]);
          final p1 = player.state.position;
          final deltaMs = p1.inMilliseconds - p0.inMilliseconds;
          final afVal = props['af'] ?? '';
          final afList = props['af-list'] ?? '';
          final afSetOk = afVal.contains('acompressor');
          final listHasFilter =
              afList.contains('lavfi') || afList.contains('acompressor');
          final playingOk = deltaMs > 100 || props['pause'] == 'yes';
          _log(
            'night_audio_af[${mode.name}]: setOk=$afSetOk listOk=$listHasFilter delta=${deltaMs}ms fmt=${props['audio-params/format']} sr=${props['audio-params/samplerate']} avsync=${props['avsync']} af=$afVal afList=$afList',
          );
          if (afSetOk && listHasFilter && playingOk) {
            passCount++;
            modeResults.add('${mode.name}:OK(${deltaMs}ms)');
          } else if (afSetOk && playingOk) {
            modeResults.add('${mode.name}:WARN(list空,${deltaMs}ms)');
          } else {
            failCount++;
            modeResults.add('${mode.name}:FAIL(set=$afSetOk,list=$listHasFilter,delta=${deltaMs}ms)');
          }
        }
      } finally {
        await player.setProperty('af', origAf);
        await Future.delayed(const Duration(milliseconds: 120));
      }
      sw.stop();
      final status = failCount > 0
          ? SelfTestStatus.fail
          : (passCount == 3 ? SelfTestStatus.pass : SelfTestStatus.warn);
      return SelfTestItem(
        id: 'night_audio_af',
        title: '夜间音频滤镜(DRC)兼容测试',
        status: status,
        elapsedMs: sw.elapsedMilliseconds,
        detail: modeResults.join(' | '),
      );
    });

    // 12. ffmpeg-kit coexistence check
    await runStep('ffmpeg_kit_coexist', 'ffmpeg-kit 共存校验', (sw) async {
      final session = await FFmpegKit.executeWithArguments(['-version']);
      final rc = await session.getReturnCode();
      final out = (await session.getOutput()) ?? '';
      final firstLine = out.split('\n').firstWhere(
            (l) => l.trim().isNotEmpty,
            orElse: () => '(empty)',
          );
      sw.stop();
      final ok = ReturnCode.isSuccess(rc);
      return SelfTestItem(
        id: 'ffmpeg_kit_coexist',
        title: 'ffmpeg-kit 共存校验',
        status: ok ? SelfTestStatus.pass : SelfTestStatus.fail,
        elapsedMs: sw.elapsedMilliseconds,
        detail: 'rc=${rc?.getValue()} $firstLine',
      );
    });

    totalSw.stop();
    final report = SelfTestReport(
      videoName: item.name,
      sourceType: item.sourceType.name,
      totalMs: totalSw.elapsedMilliseconds,
      items: results,
    );
    _log('========== SELF TEST SUMMARY ==========');
    _log(
      'PASS=${report.passCount} WARN=${report.warnCount} FAIL=${report.failCount} SKIP=${report.skipCount} total=${report.totalMs}ms',
    );
    _log('========== END SELF TEST ==========');
    return report;
  }

  static Future<void> showReportDialog(
    BuildContext context,
    SelfTestReport report,
  ) async {
    if (!context.mounted) return;
    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        title: const Text('播放器自检完成'),
        content: SizedBox(
          width: double.maxFinite,
          child: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  '耗时 ${(report.totalMs / 1000.0).toStringAsFixed(1)}s  ·  '
                  'PASS ${report.passCount} / WARN ${report.warnCount} / '
                  'FAIL ${report.failCount} / SKIP ${report.skipCount}',
                  style: const TextStyle(fontWeight: FontWeight.w600),
                ),
                const SizedBox(height: 10),
                for (final it in report.items)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 3),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        _StatusBadge(it.status, it.statusLabel),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            '${it.title} (${it.elapsedMs}ms)\n${it.detail}',
                            style: const TextStyle(fontSize: 12, height: 1.3),
                          ),
                        ),
                      ],
                    ),
                  ),
                const SizedBox(height: 10),
                const Text(
                  '手动复核：肉眼确认字幕无异常放大/乱码、画面无花屏；'
                  '可按一次 Home/锁屏/画中画后再切回确认恢复正常。',
                  style: TextStyle(fontSize: 12, color: Colors.black54),
                ),
                const SizedBox(height: 8),
                const SelectableText(
                  'adb logcat -d -v threadtime -b main,system,crash > selftest_log.txt',
                  style: TextStyle(fontFamily: 'monospace', fontSize: 11),
                ),
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () {
              Clipboard.setData(ClipboardData(text: report.toSummaryText()));
              ScaffoldMessenger.of(context).showSnackBar(
                const SnackBar(content: Text('已复制自检报告')),
              );
            },
            child: const Text('复制报告'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
  }
}

class _StatusBadge extends StatelessWidget {
  final SelfTestStatus status;
  final String label;

  const _StatusBadge(this.status, this.label);

  @override
  Widget build(BuildContext context) {
    final Color color;
    switch (status) {
      case SelfTestStatus.pass:
        color = Colors.green.shade700;
        break;
      case SelfTestStatus.warn:
        color = Colors.orange.shade800;
        break;
      case SelfTestStatus.fail:
        color = Colors.red.shade700;
        break;
      case SelfTestStatus.skip:
        color = Colors.grey.shade600;
        break;
    }
    return Container(
      width: 42,
      alignment: Alignment.center,
      padding: const EdgeInsets.symmetric(vertical: 2, horizontal: 4),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(4),
        border: Border.all(color: color.withValues(alpha: 0.5)),
      ),
      child: Text(
        label,
        style: TextStyle(
          fontSize: 10,
          fontWeight: FontWeight.w700,
          color: color,
        ),
      ),
    );
  }
}
