import 'dart:math';

import '../models/browser_item.dart';

enum PlayLoopMode { listLoop, singleLoop, sequential, shuffle }

/// 播放列表与循环/随机切歌控制器，从播放器 UI 中解耦。
class PlaylistController {
  final List<BrowserItem> playlist;
  int currentIndex;
  PlayLoopMode loopMode;

  final List<int> _shuffleHistory = [];
  final Random _random = Random();

  PlaylistController({
    required this.playlist,
    required this.currentIndex,
    this.loopMode = PlayLoopMode.listLoop,
  });

  BrowserItem get currentItem => playlist[currentIndex];
  int get length => playlist.length;

  bool get canGoPrev {
    if (length <= 1) return false;
    if (loopMode == PlayLoopMode.sequential) return currentIndex > 0;
    return true;
  }

  bool get canGoNext {
    if (length <= 1) return false;
    if (loopMode == PlayLoopMode.sequential) return currentIndex < length - 1;
    return true;
  }

  /// 计算下一首目标索引；返回 `-1` 表示仅需从头重播当前条目，返回 `null` 表示停止。
  int? resolveNextIndex({bool fromCompletion = false}) {
    if (length == 0) return null;
    if (fromCompletion && loopMode == PlayLoopMode.singleLoop) {
      return -1;
    }
    if (length == 1) {
      if (loopMode == PlayLoopMode.listLoop ||
          loopMode == PlayLoopMode.shuffle ||
          !fromCompletion) {
        return -1;
      }
      return null;
    }
    if (loopMode == PlayLoopMode.shuffle) {
      _shuffleHistory.add(currentIndex);
      if (_shuffleHistory.length > 50) _shuffleHistory.removeAt(0);
      int next = _random.nextInt(length);
      if (next == currentIndex) {
        next = (next + 1 + _random.nextInt(length - 1)) % length;
      }
      return next;
    }
    if (currentIndex < length - 1) {
      return currentIndex + 1;
    }
    if (loopMode == PlayLoopMode.listLoop ||
        (loopMode == PlayLoopMode.singleLoop && !fromCompletion)) {
      return 0;
    }
    return null;
  }

  /// 计算上一首目标索引；返回 `-1` 表示从头重播当前条目，返回 `null` 表示无上一首。
  int? resolvePrevIndex() {
    if (length == 0) return null;
    if (length == 1) return -1;
    if (loopMode == PlayLoopMode.shuffle) {
      if (_shuffleHistory.isNotEmpty) {
        return _shuffleHistory.removeLast().clamp(0, length - 1);
      }
      int prev = _random.nextInt(length);
      if (prev == currentIndex) prev = (prev + 1) % length;
      return prev;
    }
    if (currentIndex > 0) return currentIndex - 1;
    if (loopMode != PlayLoopMode.sequential) return length - 1;
    return null;
  }

  PlayLoopMode cycleMode() {
    loopMode = PlayLoopMode.values[(loopMode.index + 1) % PlayLoopMode.values.length];
    return loopMode;
  }

  static String modeLabel(PlayLoopMode mode) {
    switch (mode) {
      case PlayLoopMode.listLoop:
        return '循环播放';
      case PlayLoopMode.singleLoop:
        return '单文件循环';
      case PlayLoopMode.sequential:
        return '顺序播放';
      case PlayLoopMode.shuffle:
        return '随机播放';
    }
  }
}
