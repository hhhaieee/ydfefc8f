import 'dart:math' as math;

import 'package:shared_preferences/shared_preferences.dart';

/// 密码试错防护：连续输错达到阈值后进入递增锁定，锁定期间一律拒绝校验。
///
/// 状态持久化到 SharedPreferences，杀进程/重启 App 也无法清零；
/// 任一门禁验证成功后调用 [reset] 清零。两个门禁各用一个独立的 [key]，
/// 互不干扰（App 安装门禁、百宝袋门禁分别计数）。
class PasswordAttemptGuard {
  PasswordAttemptGuard(this.key);

  /// 门禁标识，例如 'app_install' / 'baibao'，决定持久化 key。
  final String key;

  /// 连续失败达到该次数后开始锁定。
  static const int threshold = 5;

  String get _failuresKey => 'pwguard.$key.failures';
  String get _lockedUntilKey => 'pwguard.$key.lockedUntil';

  /// 当前剩余锁定秒数（0 表示未锁定、可以校验）。
  Future<int> remainingSeconds() async {
    final prefs = await SharedPreferences.getInstance();
    final until = prefs.getInt(_lockedUntilKey) ?? 0;
    final left = (until - DateTime.now().millisecondsSinceEpoch) ~/ 1000;
    return left > 0 ? left : 0;
  }

  /// 锁定是否已生效。
  Future<bool> isLocked() async => (await remainingSeconds()) > 0;

  /// 记录一次校验失败。
  ///
  /// 返回本次失败后剩余的「还可尝试次数」；若已达到阈值并进入锁定，
  /// 返回负数，其绝对值为本次锁定的秒数（用于 UI 提示）。
  Future<int> recordFailure() async {
    final prefs = await SharedPreferences.getInstance();
    var failures = (prefs.getInt(_failuresKey) ?? 0) + 1;
    await prefs.setInt(_failuresKey, failures);
    if (failures < threshold) {
      return threshold - failures;
    }
    // 达到阈值：锁定 30s、60s、120s、240s、480s……封顶 1 小时。
    final level = failures - threshold;
    final seconds = math.min(30 * math.pow(2, level).toInt(), 3600);
    await prefs.setInt(
      _lockedUntilKey,
      DateTime.now().millisecondsSinceEpoch + seconds * 1000,
    );
    return -seconds;
  }

  /// 校验成功后清零失败计数与锁定。
  Future<void> reset() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_failuresKey);
    await prefs.remove(_lockedUntilKey);
  }
}
