import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:duanju_app/password_attempt_guard.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
  });

  test('阈值内失败只返回剩余次数，不锁定', () async {
    final guard = PasswordAttemptGuard('app_install');
    for (var expected = 4; expected >= 1; expected--) {
      final state = await guard.recordFailure();
      expect(state, expected);
      expect(await guard.isLocked(), isFalse);
    }
  });

  test('达到阈值后进入锁定，返回负的锁定秒数', () async {
    final guard = PasswordAttemptGuard('baibao');
    int? last;
    for (var i = 0; i < PasswordAttemptGuard.threshold; i++) {
      last = await guard.recordFailure();
    }
    // 第 5 次（达到阈值）失败：level=0，锁 30 秒。
    expect(last, -30);
    expect(await guard.isLocked(), isTrue);
    final left = await guard.remainingSeconds();
    expect(left, greaterThan(0));
    expect(left, lessThanOrEqualTo(30));
  });

  test('reset 清零失败计数与锁定', () async {
    final guard = PasswordAttemptGuard('app_install');
    for (var i = 0; i < PasswordAttemptGuard.threshold + 2; i++) {
      await guard.recordFailure();
    }
    expect(await guard.isLocked(), isTrue);
    await guard.reset();
    expect(await guard.isLocked(), isFalse);
    // 清零后重新从阈值-1 开始计数。
    expect(await guard.recordFailure(), PasswordAttemptGuard.threshold - 1);
  });

  test('两个门禁的计数互相独立', () async {
    final install = PasswordAttemptGuard('app_install');
    final baibao = PasswordAttemptGuard('baibao');
    for (var i = 0; i < 3; i++) {
      await install.recordFailure();
    }
    // 百宝袋门禁不受 App 安装门禁失败影响。
    expect(await baibao.recordFailure(),
        PasswordAttemptGuard.threshold - 1);
    expect(await install.remainingSeconds(), 0);
    expect(await baibao.remainingSeconds(), 0);
  });

  test('锁定秒数封顶 3600 秒，不溢出', () async {
    final guard = PasswordAttemptGuard('baibao');
    for (var i = 0; i < PasswordAttemptGuard.threshold + 20; i++) {
      await guard.recordFailure();
    }
    expect(await guard.isLocked(), isTrue);
    expect(await guard.remainingSeconds(), lessThanOrEqualTo(3600));
  });
}
