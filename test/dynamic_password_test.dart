import 'package:flutter_test/flutter_test.dart';
import 'package:duanju_app/dynamic_password.dart';

void main() {
  group('动态密码按北京时间生成', () {
    // 生成函数接收的 DateTime 参数即代表"北京时间"，直接读取其年月日。
    // 真实运行时由 beijingNow() 把设备当前时刻换算成北京时间后传入。

    test('百宝袋密码为 ddMM（短码，日+月）', () {
      expect(baibaoPassword(DateTime(2026, 12, 18, 12)), '1812');
      expect(baibaoPassword(DateTime(2026, 1, 9, 12)), '0901');
      expect(baibaoPassword(DateTime(2026, 11, 30, 12)), '3011');
    });

    test('App 安装密码为 ddMM + 年后两位（长码）', () {
      expect(appInstallPassword(DateTime(2026, 12, 18, 12)), '181226');
      expect(appInstallPassword(DateTime(2026, 1, 9, 12)), '090126');
      expect(appInstallPassword(DateTime(2031, 3, 5, 12)), '050331');
    });

    test('长码 = 短码 + 年后两位（两个密码的逻辑联系）', () {
      for (final date in [
        DateTime(2026, 12, 18, 12),
        DateTime(2026, 1, 9, 12),
        DateTime(2031, 3, 5, 12),
      ]) {
        final short = baibaoPassword(date);
        final long = appInstallPassword(date);
        final yearTail = date.year.toString().padLeft(4, '0').substring(2);
        expect(long, '$short$yearTail');
      }
    });

    test('跨零点：北京时间 19 日 00:30 归到 19 日', () {
      final justAfterMidnight = DateTime(2026, 12, 19, 0, 30);
      expect(baibaoPassword(justAfterMidnight), '1912');
      expect(appInstallPassword(justAfterMidnight), '191226');
    });

    test('beijingNow 基于 UTC+8，与设备本地时区无关', () {
      final now = beijingNow();
      final expected = DateTime.now().toUtc().add(const Duration(hours: 8));
      expect(now.toIso8601String().substring(0, 16),
          expected.toIso8601String().substring(0, 16));
      expect(baibaoPassword(now), baibaoPassword(expected));
    });

    test('校验只接受纯数字当日密码，拒绝旧固定密码', () {
      final now = beijingNow();
      expect(matchesBaibaoPassword(baibaoPassword(now)), isTrue);
      expect(matchesAppInstallPassword(appInstallPassword(now)), isTrue);
      expect(matchesBaibaoPassword('fafa'), isFalse);
      expect(matchesAppInstallPassword('caicai'), isFalse);
      // 两种密码不再互换：短码不能当安装密码，长码不能当百宝袋密码。
      expect(matchesAppInstallPassword(baibaoPassword(now)), isFalse);
      expect(matchesBaibaoPassword(appInstallPassword(now)), isFalse);
    });
  });
}
