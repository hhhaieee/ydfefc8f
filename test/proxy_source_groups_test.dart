import 'package:duanju_app/models.dart';
import 'package:duanju_app/ui/settings/settings_sections.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const sites = <SourceSite>[
    SourceSite('normal', '普通站', '', adult: false),
    SourceSite('adult', '限制站', '', adult: true),
    SourceSite('grouped', '普通分组站', '', group: 'g', groupLabel: '分组'),
    SourceSite('grouped_adult', '限制分组站', '',
        group: 'ga', groupLabel: '限制分组', adult: true),
  ];

  test('解锁：全部站源分组都出现在代理设置', () {
    final groups = visibleProxyGroups(sites: sites, adultLocked: false);
    expect(groups, {
      'normal': '普通站',
      'adult': '限制站',
      'g': '分组',
      'ga': '限制分组',
    });
  });

  test('隐藏片源锁打开：限制级站源分组被隐藏', () {
    final groups = visibleProxyGroups(sites: sites, adultLocked: true);
    expect(groups, {
      'normal': '普通站',
      'g': '分组',
    });
    expect(groups.containsKey('adult'), isFalse);
    expect(groups.containsKey('ga'), isFalse);
  });

  test('全部为限制级且锁打开时返回空分组', () {
    const adultOnly = <SourceSite>[
      SourceSite('a', 'A', '', adult: true),
      SourceSite('b', 'B', '', adult: true),
    ];
    expect(
      visibleProxyGroups(sites: adultOnly, adultLocked: true),
      isEmpty,
    );
    expect(
      visibleProxyGroups(sites: adultOnly, adultLocked: false).length,
      2,
    );
  });
}
