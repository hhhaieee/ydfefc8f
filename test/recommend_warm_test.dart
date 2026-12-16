import 'package:duanju_app/ui/recommend/recommend_page.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('推荐刷剧预热窗口 recommendWarmAhead', () {
    test('单集剧多预热：4 部', () {
      expect(recommendWarmAhead(1), 4);
    });

    test('多集剧维持 2 部', () {
      expect(recommendWarmAhead(2), 2);
      expect(recommendWarmAhead(12), 2);
      expect(recommendWarmAhead(80), 2);
    });

    test('集数未知(<=0)按多集处理，维持 2 部', () {
      expect(recommendWarmAhead(0), 2);
      expect(recommendWarmAhead(-1), 2);
    });
  });
}
