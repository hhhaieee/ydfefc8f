import 'dart:async';

/// 聚合搜索的并发调度器。
///
/// 一次聚合搜索会覆盖十几个站源，如果全部同时下发，原生层的读请求名额会被
/// 一次性占满（见 native/core/app_requests.go），后面的站源会直接失败并提示
/// 「正在处理的请求较多，请稍后重试」。这里限制同时在跑的任务数，其余排队
/// 补位；万一仍撞上名额占满，退避后自动重试。
class AggregateSearchPool<T> {
  AggregateSearchPool({
    required this.limit,
    required this.retryDelay,
    required this.run,
    required this.isBusy,
    bool Function(T item)? keep,
    this.maxRetries = 1,
  }) : assert(limit > 0),
       _keep = keep ?? _alwaysKeep;

  static bool _alwaysKeep(Object? _) => true;

  /// 同时在跑的任务上限。
  final int limit;

  /// 撞上「请求较多」后的退避时长。
  final Duration retryDelay;

  /// 单个任务的执行体；异常由调用方自行写入界面状态，这里只保证名额释放。
  final Future<void> Function(T item) run;

  /// 任务结束后判断是否属于「名额占满」类失败，需要退避重试。
  final bool Function(T item) isBusy;

  /// 任务是否仍然有效（例如换关键词后旧结果已作废），无效的排队任务直接丢弃。
  final bool Function(T item) _keep;

  /// 单个任务最多自动重试的次数。
  final int maxRetries;

  int _active = 0;
  bool _disposed = false;
  final List<({T item, int attempt})> _queue = [];

  /// 正在执行的任务数。
  int get active => _active;

  /// 仍在排队等待名额的任务数。
  int get pending => _queue.length;

  void add(T item) {
    if (_disposed) return;
    _queue.add((item: item, attempt: 0));
    _pump();
  }

  /// 丢弃所有还在排队的任务；已在执行的任务跑完后不会再补位（队列已空）。
  void clear() => _queue.clear();

  void dispose() {
    _disposed = true;
    _queue.clear();
  }

  void _pump() {
    while (_active < limit && _queue.isNotEmpty) {
      final task = _queue.removeAt(0);
      if (!_keep(task.item)) continue;
      _active++;
      unawaited(_run(task));
    }
  }

  Future<void> _run(({T item, int attempt}) task) async {
    try {
      await run(task.item);
    } catch (_) {
      // run 自己负责记录失败状态；这里吞掉异常确保名额一定归还。
    } finally {
      _active--;
    }
    if (_disposed || !_keep(task.item)) {
      _pump();
      return;
    }
    if (isBusy(task.item) && task.attempt < maxRetries) {
      await Future<void>.delayed(retryDelay);
      if (!_disposed && _keep(task.item)) {
        _queue.add((item: task.item, attempt: task.attempt + 1));
      }
    }
    _pump();
  }
}
