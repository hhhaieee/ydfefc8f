// 按北京时间（UTC+8 写死，不依赖设备本地时区）生成的每日动态密码。
//
// 两个密码共用同一个「日+月」短码，长码 = 短码 + 年份后两位：
// - 百宝袋密码：日在前、月在后，ddMM。例：12 月 18 日 -> 1812。普通用户经常输入，故用短码。
// - App 安装密码：ddMM + 年份后两位。例：2026 年 12 月 18 日 -> 1812 + 26 = 181226。
//   只在首次安装输入一次，故用长码；记住百宝袋短码再补两位年尾即得。

/// 北京时间此刻。用 UTC +8 小时计算，忽略设备所在时区。
DateTime beijingNow() => DateTime.now().toUtc().add(const Duration(hours: 8));

String _two(int value) => value.toString().padLeft(2, '0');

/// 百宝袋密码（ddMM，日+月）。普通用户每次进入百宝袋都要输入，故用短码。
String baibaoPassword([DateTime? at]) {
  final now = at ?? beijingNow();
  return '${_two(now.day)}${_two(now.month)}';
}

/// App 安装密码（ddMM + 年份后两位）。首次安装只输一次，故用长码。
String appInstallPassword([DateTime? at]) {
  final now = at ?? beijingNow();
  final year = now.year.toString().padLeft(4, '0');
  return '${_two(now.day)}${_two(now.month)}${year.substring(2)}';
}

/// 校验百宝袋密码：接受今天与昨天两天的值，避免跨零点前后失配。
bool matchesBaibaoPassword(String input) {
  final value = input.trim();
  final now = beijingNow();
  final yesterday = now.subtract(const Duration(days: 1));
  return value == baibaoPassword(now) || value == baibaoPassword(yesterday);
}

/// 校验 App 安装密码：接受今天与昨天两天的值，避免跨零点前后失配。
bool matchesAppInstallPassword(String input) {
  final value = input.trim();
  final now = beijingNow();
  final yesterday = now.subtract(const Duration(days: 1));
  return value == appInstallPassword(now) ||
      value == appInstallPassword(yesterday);
}
