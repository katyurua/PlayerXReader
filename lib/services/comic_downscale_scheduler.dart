import 'dart:collection';

import '../models/comic_settings.dart';
import 'streaming_zip_reader.dart';

/// 漫画后台全量 Downscale 2:1 双向优先队列调度器：
/// 从当前页出发按 `anchor -> +1 -> +2 -> -1 -> +3 -> +4 -> -2...` 顺序处理全本；
/// 翻页时立即清空等待队列并跳过正在处理或已完成的页，不中断正在执行中的任务。
class ComicDownscaleScheduler {
  int _sessionId = 0;
  final Queue<int> _queue = Queue<int>();
  final Set<int> _active = {};
  final Set<int> _done = {};

  void stop() {
    _sessionId++;
    _queue.clear();
    _active.clear();
    _done.clear();
  }

  /// 生成 2:1 双向优先队列：如 anchor=33 -> 33,34,35,32,36,37,31,38,39,30,40,41...
  static List<int> buildPriorityOrder(int anchor, int totalPages) {
    final order = <int>[];
    if (totalPages <= 0) return order;
    final a = anchor.clamp(0, totalPages - 1);
    order.add(a);
    int fwd = 1;
    int bwd = 1;
    while (a + fwd < totalPages || a - bwd >= 0) {
      for (int k = 0; k < 2; k++) {
        if (a + fwd < totalPages) order.add(a + fwd);
        fwd++;
      }
      if (a - bwd >= 0) order.add(a - bwd);
      bwd++;
    }
    return order;
  }

  void schedule({
    required ComicPageSource? reader,
    required ComicSettings settings,
    required int anchorPage,
    required int totalPages,
    required bool Function() isActive,
  }) {
    if (!isActive() ||
        reader == null ||
        !settings.autoDownscale ||
        totalPages <= 0) {
      return;
    }
    final sid = _sessionId;
    _queue.clear();
    final order = buildPriorityOrder(anchorPage, totalPages);
    for (final idx in order) {
      if (_active.contains(idx) || _done.contains(idx)) continue;
      if (reader.getCachedPageSync(idx) != null) {
        _done.add(idx);
        continue;
      }
      _queue.addLast(idx);
    }

    final maxWorkers = settings.downscaleConcurrency.clamp(1, 6);
    while (_active.length < maxWorkers && _queue.isNotEmpty) {
      _launchNext(
        sid: sid,
        reader: reader,
        settings: settings,
        isActive: isActive,
      );
    }
  }

  void _launchNext({
    required int sid,
    required ComicPageSource reader,
    required ComicSettings settings,
    required bool Function() isActive,
  }) {
    if (!isActive() ||
        sid != _sessionId ||
        !settings.autoDownscale ||
        _queue.isEmpty) {
      return;
    }
    final idx = _queue.removeFirst();
    if (_active.contains(idx) || _done.contains(idx)) {
      if (_queue.isNotEmpty) {
        _launchNext(
          sid: sid,
          reader: reader,
          settings: settings,
          isActive: isActive,
        );
      }
      return;
    }

    _active.add(idx);
    reader.getPageResult(idx, prefetchNeighbors: false).then((res) {
      _active.remove(idx);
      if (sid == _sessionId && res.bytes != null) {
        _done.add(idx);
      }
      if (!isActive() || sid != _sessionId || !settings.autoDownscale) {
        return;
      }
      final maxWorkers = settings.downscaleConcurrency.clamp(1, 6);
      while (_active.length < maxWorkers && _queue.isNotEmpty) {
        _launchNext(
          sid: sid,
          reader: reader,
          settings: settings,
          isActive: isActive,
        );
      }
    }).catchError((_) {
      _active.remove(idx);
      if (isActive() &&
          sid == _sessionId &&
          settings.autoDownscale &&
          _queue.isNotEmpty) {
        _launchNext(
          sid: sid,
          reader: reader,
          settings: settings,
          isActive: isActive,
        );
      }
    });
  }
}
