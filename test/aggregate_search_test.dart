import 'dart:async';

import 'package:duanju_app/aggregate_search.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('同时在跑的任务不超过上限，名额空出后按顺序补位', () async {
    final started = <int>[];
    final gates = <int, Completer<void>>{};
    final pool = AggregateSearchPool<int>(
      limit: 3,
      retryDelay: Duration.zero,
      run: (item) {
        started.add(item);
        final gate = gates[item] = Completer<void>();
        return gate.future;
      },
      isBusy: (_) => false,
    );
    for (var i = 0; i < 8; i++) {
      pool.add(i);
    }
    await Future<void>.delayed(Duration.zero);
    expect(started, [0, 1, 2]);
    expect(pool.active, 3);
    expect(pool.pending, 5);

    gates[0]!.complete();
    await Future<void>.delayed(Duration.zero);
    expect(started, [0, 1, 2, 3]);
    expect(pool.active, 3);

    for (final item in [1, 2, 3, 4, 5, 6, 7]) {
      while (!started.contains(item)) {
        await Future<void>.delayed(Duration.zero);
      }
      gates[item]!.complete();
      await Future<void>.delayed(Duration.zero);
    }
    expect(started, [0, 1, 2, 3, 4, 5, 6, 7]);
    expect(pool.active, 0);
    expect(pool.pending, 0);
  });

  test('任务抛异常也会归还名额', () async {
    final pool = AggregateSearchPool<int>(
      limit: 1,
      retryDelay: Duration.zero,
      run: (item) async {
        if (item == 0) throw StateError('boom');
      },
      isBusy: (_) => false,
    );
    pool.add(0);
    pool.add(1);
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
    expect(pool.active, 0);
    expect(pool.pending, 0);
  });

  test('撞上「请求较多」时自动重试一次，之后不再重试', () async {
    final attempts = <int>[];
    final pool = AggregateSearchPool<int>(
      limit: 2,
      retryDelay: const Duration(milliseconds: 5),
      run: (item) async => attempts.add(item),
      isBusy: (item) => item == 1,
    );
    pool.add(1);
    await Future<void>.delayed(const Duration(milliseconds: 40));
    expect(attempts, [1, 1]);

    final healthy = <int>[];
    final second = AggregateSearchPool<int>(
      limit: 1,
      retryDelay: const Duration(milliseconds: 5),
      run: (item) async => healthy.add(item),
      isBusy: (_) => false,
    );
    second.add(7);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(healthy, [7]);
  });

  test('clear 后排队任务不再执行，keep=false 的任务直接丢弃', () async {
    final started = <int>[];
    final gate = Completer<void>();
    final pool = AggregateSearchPool<int>(
      limit: 1,
      retryDelay: Duration.zero,
      run: (item) {
        started.add(item);
        return item == 0 ? gate.future : Future<void>.value();
      },
      isBusy: (_) => false,
    );
    for (var i = 0; i < 4; i++) {
      pool.add(i);
    }
    await Future<void>.delayed(Duration.zero);
    expect(started, [0]);
    pool.clear();
    gate.complete();
    await Future<void>.delayed(Duration.zero);
    expect(started, [0]);
    expect(pool.pending, 0);

    final kept = <int>[];
    final filtered = AggregateSearchPool<int>(
      limit: 2,
      retryDelay: Duration.zero,
      run: (item) async => kept.add(item),
      isBusy: (_) => false,
      keep: (item) => item.isEven,
    );
    for (final item in [1, 2, 3, 4]) {
      filtered.add(item);
    }
    await Future<void>.delayed(Duration.zero);
    expect(kept, [2, 4]);
  });

  test('dispose 后不再接受新任务', () async {
    var calls = 0;
    final pool = AggregateSearchPool<int>(
      limit: 1,
      retryDelay: Duration.zero,
      run: (_) async => calls++,
      isBusy: (_) => false,
    );
    pool.dispose();
    pool.add(1);
    await Future<void>.delayed(Duration.zero);
    expect(calls, 0);
  });
}
