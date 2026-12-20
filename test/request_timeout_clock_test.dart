import 'dart:async';

import 'package:duanju_app/core_bridge.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  tearDown(() => RequestTimeoutClock.setForeground(true));

  test('后台期间暂停超时计时，回前台后继续剩余时间', () async {
    final pending = Completer<void>();
    var timedOut = false;
    unawaited(
      RequestTimeoutClock.guard(
        pending.future,
        const Duration(milliseconds: 80),
      ).then<void>((_) {}, onError: (Object _) => timedOut = true),
    );
    await Future<void>.delayed(const Duration(milliseconds: 30));
    RequestTimeoutClock.setForeground(false);
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(timedOut, isFalse);
    RequestTimeoutClock.setForeground(true);
    await Future<void>.delayed(const Duration(milliseconds: 120));
    expect(timedOut, isTrue);
  });

  test('前台请求超时会抛出 TimeoutException', () async {
    await expectLater(
      RequestTimeoutClock.guard(
        Completer<void>().future,
        const Duration(milliseconds: 20),
      ),
      throwsA(isA<TimeoutException>()),
    );
  });

  test('超时前完成的请求正常返回', () async {
    final result = await RequestTimeoutClock.guard(
      Future<int>.value(7),
      const Duration(milliseconds: 100),
    );
    expect(result, 7);
  });
}
