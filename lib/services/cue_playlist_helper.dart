import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';

import '../models/browser_item.dart';
import 'app_logger.dart';
import 'cue_parser.dart';
import 'remote_server_repository.dart';

/// 将包含一个或多个 `.cue` + 整轨音频（如 `.wav` / `.flac`）的专辑文件夹展开为可切歌的虚拟播放列表。
///
/// 设计要点：
/// - 支持同一文件夹内存在多组 `.cue` + `.wav`（例如 CD1/CD2）；
/// - 复用 Android 原生 `decodeCueBytes` 自动识别 GBK / Shift-JIS / UTF-8；
/// - 并行读取并解析多个 `.cue`，零串行等待；
/// - 点击 `.cue` 或其对应的 `.wav` 均可跳转到对应专辑/碟片的首曲，并在播放列表内自由切歌；
/// - 同一文件夹内未被 `.cue` 引用的独立音频文件会原样保留在列表中。
class CuePlaylistHelper {
  CuePlaylistHelper._();

  static const MethodChannel _musicCacheChannel =
      MethodChannel('com.katyurua.playerxreader/music_cache');

  /// 使用原生编码探测器解码 CUE 文本字节（失败时回退 UTF-8 allowMalformed）。
  static Future<String> decodeCueBytes(Uint8List bytes) async {
    if (Platform.isAndroid) {
      try {
        final res = await _musicCacheChannel.invokeMapMethod<String, dynamic>(
          'decodeCueBytes',
          {'bytes': bytes},
        );
        if (res != null && res['ok'] == true && res['text'] is String) {
          AppLogger.instance.log(
            'CUE_PLAY',
            'CUE 编码识别成功: charset=${res['charset']} bytes=${bytes.length}',
          );
          return res['text'] as String;
        }
      } catch (e) {
        AppLogger.instance.log('CUE_PLAY', '原生 CUE 编码识别失败，回退 UTF-8: $e');
      }
    }
    return utf8.decode(bytes, allowMalformed: true);
  }

  static Future<CueSheet?> _readAndParseCue(
    BrowserItem cueItem, {
    required String fallbackAlbumTitle,
  }) async {
    try {
      Uint8List? bytes;
      if (cueItem.sourceType == MediaSourceType.local) {
        final f = File(cueItem.path);
        if (await f.exists()) {
          bytes = await f.readAsBytes();
        }
      } else {
        bytes = await RemoteServerRepository.instance.readFileBytes(cueItem);
      }
      if (bytes == null || bytes.isEmpty) {
        AppLogger.instance.log('CUE_PLAY', 'CUE 文件为空或读取失败: ${cueItem.name}');
        return null;
      }
      final text = await decodeCueBytes(bytes);
      final sheet = CueParser.parse(text, fallbackAlbumTitle: fallbackAlbumTitle);
      if (sheet.tracks.isEmpty) {
        AppLogger.instance.log('CUE_PLAY', 'CUE 未解析出有效音轨: ${cueItem.name}');
        return null;
      }
      return sheet;
    } catch (e) {
      AppLogger.instance.log('CUE_PLAY', '解析 CUE 失败(${cueItem.name}): $e');
      return null;
    }
  }

  static BrowserItem? _matchSourceAudio(
    String srcFileName,
    Map<String, BrowserItem> audioByLowerName,
  ) {
    final lower = srcFileName.trim().toLowerCase();
    final direct = audioByLowerName[lower];
    if (direct != null) return direct;

    // 兜底：若 CUE 内写错扩展名（如 .wav 实际为 .flac），尝试按去扩展名的主文件名匹配
    final dot = lower.lastIndexOf('.');
    final stem = dot <= 0 ? lower : lower.substring(0, dot);
    for (final entry in audioByLowerName.entries) {
      final entryDot = entry.key.lastIndexOf('.');
      final entryStem = entryDot <= 0 ? entry.key : entry.key.substring(0, entryDot);
      if (entryStem == stem) return entry.value;
    }
    return null;
  }

  /// 将目录内的 `.cue` 文件与音频文件展开为播放列表并定位 [tappedItem] 对应的初始下标。
  static Future<({List<BrowserItem> playlist, int initialIndex})>
      expandFolderCuePlaylist({
    required BrowserItem tappedItem,
    required List<BrowserItem> directoryItems,
    String fallbackAlbumTitle = '',
  }) async {
    final cueItems = directoryItems.where((e) => e.isCue).toList()
      ..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    final audioItems = directoryItems.where((e) => e.isAudio).toList();

    if (cueItems.isEmpty) {
      final idx = audioItems.indexWhere((e) => e.path == tappedItem.path);
      return (playlist: audioItems, initialIndex: idx >= 0 ? idx : 0);
    }

    final audioByLowerName = <String, BrowserItem>{
      for (final a in audioItems) a.name.toLowerCase(): a,
    };

    // 并行读取并解析目录内全部 .cue 文件
    final sheets = await Future.wait(
      cueItems.map(
        (c) => _readAndParseCue(c, fallbackAlbumTitle: fallbackAlbumTitle),
      ),
    );

    final playlist = <BrowserItem>[];
    final consumedAudioPaths = <String>{};
    final firstIndexByCuePath = <String, int>{};
    final firstIndexByAudioPath = <String, int>{};

    for (int ci = 0; ci < cueItems.length; ci++) {
      final cueItem = cueItems[ci];
      final sheet = sheets[ci];
      if (sheet == null) continue;

      for (final track in sheet.tracks) {
        final src = _matchSourceAudio(track.sourceFileName, audioByLowerName);
        if (src == null) {
          AppLogger.instance.log(
            'CUE_PLAY',
            'CUE 引用音频未找到: "${track.sourceFileName}" (cue=${cueItem.name})',
          );
          continue;
        }
        final physicalKey = src.cacheKey;
        final virtualIndex = playlist.length;
        final numPrefix = track.trackNumber.toString().padLeft(2, '0');
        final displayName = '$numPrefix. ${track.title}';

        final virtualItem = BrowserItem(
          name: displayName,
          path: src.path,
          isDirectory: false,
          size: src.size,
          modified: src.modified,
          sourceType: src.sourceType,
          smbServerId: src.smbServerId,
          folderCoverItem: src.folderCoverItem,
          cueTitle: track.title,
          cuePerformer: track.performer.isNotEmpty ? track.performer : null,
          cueAlbum: track.album.isNotEmpty ? track.album : null,
          cueTrackNumber: track.trackNumber,
          cueStartMs: track.startMs,
          cueEndMs: track.endMs,
          cueSourceKey: physicalKey,
        );

        playlist.add(virtualItem);
        consumedAudioPaths.add(src.path);
        firstIndexByCuePath.putIfAbsent(cueItem.path, () => virtualIndex);
        firstIndexByAudioPath.putIfAbsent(src.path, () => virtualIndex);
      }
    }

    // 保留未被任何 .cue 引用的独立音频文件
    final firstIndexByStandalonePath = <String, int>{};
    for (final a in audioItems) {
      if (consumedAudioPaths.contains(a.path)) continue;
      firstIndexByStandalonePath[a.path] = playlist.length;
      playlist.add(a);
    }

    if (playlist.isEmpty) {
      AppLogger.instance.log(
        'CUE_PLAY',
        '目录内 CUE 未能匹配到任何音频文件，回退普通列表',
      );
      final idx = audioItems.indexWhere((e) => e.path == tappedItem.path);
      return (playlist: audioItems, initialIndex: idx >= 0 ? idx : 0);
    }

    int targetIdx = 0;
    if (tappedItem.isCue) {
      targetIdx = firstIndexByCuePath[tappedItem.path] ?? 0;
    } else if (firstIndexByAudioPath.containsKey(tappedItem.path)) {
      targetIdx = firstIndexByAudioPath[tappedItem.path]!;
    } else if (firstIndexByStandalonePath.containsKey(tappedItem.path)) {
      targetIdx = firstIndexByStandalonePath[tappedItem.path]!;
    }

    AppLogger.instance.log(
      'CUE_PLAY',
      '已展开 CUE 专辑播放列表: cueCount=${cueItems.length} tracks=${playlist.length} tapped="${tappedItem.name}" startIdx=$targetIdx',
    );
    return (playlist: playlist, initialIndex: targetIdx);
  }
}
