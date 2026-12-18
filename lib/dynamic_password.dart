// 按北京时间（UTC+8 写死，不依赖设备本地时区）生成的动态密码。
//
// 两类随机时效码，结构相同（12 位 Crockford、生成起 3 小时有效、HMAC 签名），
// 但用两把不同的内置密钥签名，互不通用：
// - App 安装码：安装 App 时的门禁。
// 百宝袋码：进入百宝袋看普通插件；含限制年版另用独立密钥，可看普通+限制级。
// 装了 App 的人拿安装码进不了百宝袋。
// 另有一把永久超级码，两边门禁都认，作为离线兜底（在百宝袋可看含限制级，但不含管理权限）。

import 'dart:convert' show utf8;
import 'dart:math';

import 'package:crypto/crypto.dart';

/// 北京时间此刻。用 UTC +8 小时计算，忽略设备所在时区。
DateTime beijingNow() => DateTime.now().toUtc().add(const Duration(hours: 8));

// ---------- 随机时效码 ----------

// 两把内置密钥：藏在 App 内，改动会使对应已发出的码失效。
// 分开的目的：安装码不能当百宝袋码用（装 App 的人拿安装码进不了百宝袋）。
const String _installSecret = '3D0F7WJWKK2WCAS84JW9S2QZ8EQSR0PG';
const String _baibaoSecret = 'K3VZZZYCXYQH80BW3QRVMQZCJF2DPTV8';
const String _baibaoFullSecret = 'JWS67JC9ATPBF6X7J4JPSQS5HZPC94S8';

// Crockford Base32 字母表：去掉了易混淆的 I/L/O/U。
const String _alphabet = '0123456789ABCDEFGHJKMNPQRSTVWXYZ';

// 超级密码：两边门禁都认，任何时候都可通过，离线可用，作为故障兜底。
// 抄录下来妥善保存；它不受 3 小时时效限制。在百宝袋可看含限制级模块，管理仍需 Token。
const String superPassword = 'Z2T7S-P2DC2-M58R2-TQS7P';

/// 判断输入是否为超级密码（忽略大小写、分隔符与易混字符）。
bool isSuperPassword(String input) =>
    _normalizeCode(input) == _normalizeCode(superPassword);

// 时效码有效期（分钟）。
const int _validMinutes = 180;

// 位布局（共 60 bit = 12 位 base32）：ts(26) | nonce(10) | sig(24)。
// 26 bit 的分钟计数可用到约 2097 年，足够本 App 生命周期。
const int _nonceBits = 10;
const int _sigBits = 24;
const int _nonceMask = 0x3FF; // 10 bit
const int _sigMask = 0xFFFFFF; // 24 bit
const int _tsMask = 0x3FFFFFF; // 26 bit

/// 规范化码：转大写、去分隔符与空格、把易混字符映射回 Crockford 字母。
String _normalizeCode(String input) => input
    .toUpperCase()
    .replaceAll('-', '')
    .replaceAll(' ', '')
    .replaceAll('I', '1')
    .replaceAll('L', '1')
    .replaceAll('O', '0')
    .replaceAll('U', 'V');

/// 用指定密钥给 (时间戳, 随机数) 签名，截取前 24 bit。
int _sign(String secret, int ts, int nonce) {
  final digest = Hmac(sha256, utf8.encode(secret))
      .convert(utf8.encode('$ts:$nonce'))
      .bytes;
  return ((digest[0] << 16) | (digest[1] << 8) | digest[2]) & _sigMask;
}

String _encodeBase32(int packed, int length) {
  final buf = StringBuffer();
  for (var i = length - 1; i >= 0; i--) {
    buf.write(_alphabet[(packed >> (i * 5)) & 0x1F]);
  }
  return buf.toString();
}

int _decodeBase32(String value, int length) {
  var packed = 0;
  for (var i = 0; i < length; i++) {
    final idx = _alphabet.indexOf(value[i]);
    if (idx < 0) return -1;
    packed = (packed << 5) | idx;
  }
  return packed;
}

String _segment(String raw) =>
    '${raw.substring(0, 4)}-${raw.substring(4, 8)}-${raw.substring(8, 12)}';

/// 用 [secret] 生成一枚时效码。[at] 代表生成时刻（默认此刻），[nonce] 可注入以便测试。
String _generate(String secret, [DateTime? at, int? nonce]) {
  final now = at ?? beijingNow();
  final minute = now.millisecondsSinceEpoch ~/ 60000;
  final ts = minute & _tsMask;
  final n = (nonce ?? Random.secure().nextInt(1 << _nonceBits)) & _nonceMask;
  final sig = _sign(secret, ts, n);
  final packed = (ts << (_nonceBits + _sigBits)) | (n << _sigBits) | sig;
  return _segment(_encodeBase32(packed, 12));
}

/// 用 [secret] 校验一枚时效码；[at] 可注入以便测试时间窗口。
bool _matches(String secret, String input, [DateTime? at]) {
  final value = _normalizeCode(input);
  if (value.isEmpty) return false;
  if (value == _normalizeCode(superPassword)) return true;
  if (value.length != 12) return false;
  final packed = _decodeBase32(value, 12);
  if (packed < 0) return false;
  final sig = packed & _sigMask;
  final n = (packed >> _sigBits) & _nonceMask;
  final ts = (packed >> (_sigBits + _nonceBits)) & _tsMask;
  if (_sign(secret, ts, n) != sig) return false;
  final nowMinute = (at ?? beijingNow()).millisecondsSinceEpoch ~/ 60000;
  final delta = nowMinute - ts;
  // 允许生成端/校验端 2 分钟内的时钟偏差，超过 3 小时即失效。
  return delta >= -2 && delta <= _validMinutes;
}

/// 生成一枚 App 安装时效码：12 位 Crockford 分 3 段，生成起 3 小时内有效，每次都不同。
String appInstallPassword([DateTime? at, int? nonce]) =>
    _generate(_installSecret, at, nonce);

/// 校验 App 安装门禁：接受生效中的安装码，或永久超级码。
bool matchesAppInstallPassword(String input, [DateTime? at]) =>
    _matches(_installSecret, input, at);

/// 生成一枚百宝袋时效码：与安装码结构相同但密钥不同，两者互不通用。
String baibaoPassword([DateTime? at, int? nonce]) =>
    _generate(_baibaoSecret, at, nonce);

/// 校验百宝袋普通门禁：接受生效中的百宝袋码，或永久超级码（只进普通视图）。
bool matchesBaibaoPassword(String input, [DateTime? at]) =>
    _matches(_baibaoSecret, input, at);

/// 生成一枚百宝袋（含限制级）时效码：结构同上但独立密钥，只给能看限制模块的用户。
String baibaoFullPassword([DateTime? at, int? nonce]) =>
    _generate(_baibaoFullSecret, at, nonce);

/// 校验百宝袋（含限制级）门禁：接受生效中的全量码，或永久超级码。
bool matchesBaibaoFullPassword(String input, [DateTime? at]) =>
    _matches(_baibaoFullSecret, input, at);
