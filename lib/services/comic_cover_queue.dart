import 'dart:async';
import 'dart:collection';
import 'dart:typed_data';

class _ComicCoverTask {
  final String key;
  final int generation;
  final Future<Uint8List?> Function(bool Function() isCancelled) runner;
  final Completer<Uint8List?> completer = Completer<Uint8List?>();
  bool canceled = false;

  _ComicCoverTask({
    required this.key,
    required this.generation,
    required this.runner,
  });
}

/// 低耦合漫画封面独立并发调度队列：
/// - 独立于视频缩略图队列（避免相互阻塞）
/// - 可见优先（仅调度仍在 visibleKeys 中的任务，且优先最新可见项）
/// - 离屏任务立即从队列剔除取消，执行中任务通过 isCancelled 早停
class ComicCoverQueue {
  ComicCoverQueue({this.maxConcurrency = 3});

  int maxConcurrency;
  int _activeCount = 0;
  bool _paused = false;
  int _generation = 0;

  final Set<String> _visibleKeys = {};
  final Queue<_ComicCoverTask> _queue = Queue();
  final Map<String, _ComicCoverTask> _queuedByKey = {};
  final Set<String> _canceledRunningKeys = {};

  int get activeCount => _activeCount;
  int get pendingCount => _queue.length;

  void setPaused(bool paused) {
    _paused = paused;
    if (paused) {
      _dropAllQueued();
    } else {
      _pump();
    }
  }

  void markVisible(String key) {
    _visibleKeys.add(key);
    _canceledRunningKeys.remove(key);
    // 若任务已在排队中，将其提升至队首，保证当前视口可见优先。
    final queued = _queuedByKey[key];
    if (queued != null && !queued.canceled) {
      _queue.remove(queued);
      _queue.addFirst(queued);
    }
  }

  void cancelItem(String key) {
    _visibleKeys.remove(key);
    final queued = _queuedByKey.remove(key);
    if (queued != null) {
      queued.canceled = true;
      _queue.remove(queued);
      if (!queued.completer.isCompleted) {
        queued.completer.complete(null);
      }
      return;
    }
    _canceledRunningKeys.add(key);
  }

  void cancelAll() {
    _generation++;
    _visibleKeys.clear();
    _canceledRunningKeys.clear();
    _dropAllQueued();
  }

  Future<Uint8List?> enqueue({
    required String key,
    required Future<Uint8List?> Function(bool Function() isCancelled) runner,
  }) {
    if (_paused) return Future.value(null);
    final existing = _queuedByKey[key];
    if (existing != null && !existing.canceled) {
      return existing.completer.future;
    }
    final task = _ComicCoverTask(
      key: key,
      generation: _generation,
      runner: runner,
    );
    _queuedByKey[key] = task;
    // 最新进入视口的卡片优先处理（LIFO），快速滑动后能第一时间出当前屏幕封面。
    _queue.addFirst(task);
    _pump();
    return task.completer.future;
  }

  void _dropAllQueued() {
    while (_queue.isNotEmpty) {
      final task = _queue.removeFirst();
      _queuedByKey.remove(task.key);
      task.canceled = true;
      if (!task.completer.isCompleted) {
        task.completer.complete(null);
      }
    }
    _queuedByKey.clear();
  }

  void _pump() {
    if (_paused) return;
    while (_activeCount < maxConcurrency && _queue.isNotEmpty) {
      final task = _queue.removeFirst();
      _queuedByKey.remove(task.key);
      if (task.canceled ||
          task.generation != _generation ||
          !_visibleKeys.contains(task.key)) {
        if (!task.completer.isCompleted) {
          task.completer.complete(null);
        }
        continue;
      }
      _activeCount++;
      unawaited(_runTask(task));
    }
  }

  Future<void> _runTask(_ComicCoverTask task) async {
    bool isCancelled() =>
        _paused ||
        task.canceled ||
        task.generation != _generation ||
        _canceledRunningKeys.contains(task.key) ||
        !_visibleKeys.contains(task.key);
    try {
      if (isCancelled()) {
        if (!task.completer.isCompleted) task.completer.complete(null);
        return;
      }
      final result = await task.runner(isCancelled);
      if (!task.completer.isCompleted) {
        task.completer.complete(isCancelled() ? null : result);
      }
    } catch (_) {
      if (!task.completer.isCompleted) task.completer.complete(null);
    } finally {
      _canceledRunningKeys.remove(task.key);
      _activeCount = (_activeCount - 1).clamp(0, maxConcurrency);
      _pump();
    }
  }
}
