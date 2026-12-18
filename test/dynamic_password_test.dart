import 'package:flutter_test/flutter_test.dart';
import 'package:duanju_app/dynamic_password.dart';

void main() {
  // 用固定的"北京时间"与固定 nonce 生成，结果可复现，便于断言。
  final born = DateTime(2026, 12, 18, 22, 39);

  group('时间基准', () {
    test('beijingNow 基于 UTC+8，与设备本地时区无关', () {
      final now = beijingNow();
      final expected = DateTime.now().toUtc().add(const Duration(hours: 8));
      expect(now.toIso8601String().substring(0, 16),
          expected.toIso8601String().substring(0, 16));
    });
  });

  group('App 安装密码（随机时效码）', () {
    String codeAt(DateTime t, int nonce) => appInstallPassword(t, nonce);

    test('格式为 12 位 Crockford，分 3 段，去 I/L/O/U', () {
      final raw = codeAt(born, 12345).replaceAll('-', '');
      expect(codeAt(born, 12345).split('-').length, 3);
      expect(raw.length, 12);
      expect(RegExp(r'^[0-9A-HJ-NP-Z]{12}$').hasMatch(raw), isTrue);
    });

    test('不同 nonce 生成不同的码（每次都不同）', () {
      expect(codeAt(born, 1), isNot(codeAt(born, 2)));
    });

    test('生成的码在 3 小时窗口内可校验通过，超时失效', () {
      final code = codeAt(born, 4242);
      expect(matchesAppInstallPassword(code, born), isTrue);
      expect(matchesAppInstallPassword(code, born.add(const Duration(hours: 2, minutes: 59))), isTrue);
      expect(matchesAppInstallPassword(code, born.add(const Duration(hours: 3, minutes: 1))), isFalse);
      expect(matchesAppInstallPassword(code, born.add(const Duration(days: 1))), isFalse);
    });

    test('时钟偏差与篡改处理', () {
      final code = codeAt(born, 77);
      expect(matchesAppInstallPassword(code, born.add(const Duration(minutes: 1))), isTrue);
      expect(matchesAppInstallPassword(code, born.subtract(const Duration(minutes: 5))), isFalse);
      final raw = codeAt(born, 31337).replaceAll('-', '');
      final tampered = raw.substring(0, 5) + (raw[5] == 'Z' ? 'Y' : 'Z') + raw.substring(6);
      expect(matchesAppInstallPassword(tampered, born), isFalse);
    });

    test('忽略大小写、分隔符与易混字符', () {
      final folded = codeAt(born, 8888).toLowerCase().replaceAll('-', ' ');
      expect(matchesAppInstallPassword(folded, born), isTrue);
    });
  });

  group('百宝袋密码（随机时效码，独立密钥）', () {
    String codeAt(DateTime t, int nonce) => baibaoPassword(t, nonce);

    test('格式与安装码一致：12 位 Crockford 分 3 段', () {
      final raw = codeAt(born, 12345).replaceAll('-', '');
      expect(codeAt(born, 12345).split('-').length, 3);
      expect(RegExp(r'^[0-9A-HJ-NP-Z]{12}$').hasMatch(raw), isTrue);
    });

    test('自身时效与篡改校验', () {
      final code = codeAt(born, 555);
      expect(matchesBaibaoPassword(code, born), isTrue);
      expect(matchesBaibaoPassword(code, born.add(const Duration(hours: 2, minutes: 59))), isTrue);
      expect(matchesBaibaoPassword(code, born.add(const Duration(hours: 3, minutes: 1))), isFalse);
      final raw = code.replaceAll('-', '');
      final tampered = raw.substring(0, 5) + (raw[5] == 'Z' ? 'Y' : 'Z') + raw.substring(6);
      expect(matchesBaibaoPassword(tampered, born), isFalse);
    });
  });

  group('两码互不通用', () {
    test('安装码进不了百宝袋，百宝袋码也进不了 App', () {
      // 相同 nonce 下用各自密钥生成，签名不同，互不通用。
      final installCode = appInstallPassword(born, 4242);
      final baibaoCode = baibaoPassword(born, 4242);
      expect(installCode, isNot(baibaoCode));
      expect(matchesBaibaoPassword(installCode, born), isFalse);
      expect(matchesAppInstallPassword(baibaoCode, born), isFalse);
    });
  });

  group('超级密码（两边门禁都认，永久有效）', () {
    test('App 门禁', () {
      expect(matchesAppInstallPassword(superPassword, born), isTrue);
      expect(matchesAppInstallPassword(superPassword, born.add(const Duration(days: 999))), isTrue);
      expect(matchesAppInstallPassword(superPassword.toLowerCase(), born), isTrue);
    });

    test('百宝袋门禁', () {
      expect(matchesBaibaoPassword(superPassword, born), isTrue);
      expect(matchesBaibaoPassword(superPassword, born.add(const Duration(days: 999))), isTrue);
    });
  });

  group('百宝袋（含限制级）密码（独立密钥）', () {
    String codeAt(DateTime t, int nonce) => baibaoFullPassword(t, nonce);

    test('格式、时效与篡改校验', () {
      final code = codeAt(born, 666);
      final raw = code.replaceAll('-', '');
      expect(raw.length, 12);
      expect(RegExp(r'^[0-9A-HJ-NP-Z]{12}$').hasMatch(raw), isTrue);
      expect(matchesBaibaoFullPassword(code, born), isTrue);
      expect(matchesBaibaoFullPassword(code, born.add(const Duration(hours: 2, minutes: 59))), isTrue);
      expect(matchesBaibaoFullPassword(code, born.add(const Duration(hours: 3, minutes: 1))), isFalse);
      final tampered = raw.substring(0, 5) + (raw[5] == 'Z' ? 'Y' : 'Z') + raw.substring(6);
      expect(matchesBaibaoFullPassword(tampered, born), isFalse);
    });

    test('与安装码、普通百宝袋码三码互不通用', () {
      final fullCode = codeAt(born, 4242);
      expect(matchesBaibaoPassword(fullCode, born), isFalse);
      expect(matchesAppInstallPassword(fullCode, born), isFalse);
      expect(matchesBaibaoFullPassword(baibaoPassword(born, 4242), born), isFalse);
      expect(matchesBaibaoFullPassword(appInstallPassword(born, 4242), born), isFalse);
    });

    test('超级密码也可通过', () {
      expect(matchesBaibaoFullPassword(superPassword, born), isTrue);
      expect(matchesBaibaoFullPassword(superPassword, born.add(const Duration(days: 999))), isTrue);
    });
  });

  group('拒绝非法输入', () {
    test('空串、乱码被拒', () {
      expect(matchesAppInstallPassword('', born), isFalse);
      expect(matchesAppInstallPassword('caicai', born), isFalse);
      expect(matchesBaibaoPassword('', born), isFalse);
      expect(matchesBaibaoPassword('caicai', born), isFalse);
    });
  });
}
