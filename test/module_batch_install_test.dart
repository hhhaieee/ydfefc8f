import 'package:duanju_app/core_bridge.dart';
import 'package:duanju_app/models.dart';
import 'package:duanju_app/source_modules.dart';
import 'package:duanju_app/ui/modules/module_install.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fakes.dart';

/// installModule 用 token 当 id；token 为 "bad" 时模拟安装失败。
class _InstallRepo extends FakeRepository {
  final installed = <String>[];

  @override
  Future<String> installModule(String token) async {
    if (token == 'bad') throw AppFailure('安装失败');
    installed.add(token);
    return token;
  }
}

void main() {
  setUp(() {
    SourceSite.install([
      for (final id in ['甲', '乙', '丙', 'ok', 'two']) SourceSite(id, id, ''),
    ]);
  });

  test('批量安装：全部成功，汇总成功数且不触发设备注册', () async {
    final repo = _InstallRepo();
    final store = await openStore();
    final tasks = [
      for (final name in ['甲', '乙', '丙'])
        (
          label: name,
          prepare: () async => SourceModule(id: name, name: name, token: name),
        ),
    ];

    final result = await installPreparedModules(repo, store, tasks);

    expect(result, '已安装 3 个站源：甲、乙、丙');
    expect(repo.installed, ['甲', '乙', '丙']);
  });

  test('批量安装：个别 prepare 失败不影响其余，失败计入汇总', () async {
    final repo = _InstallRepo();
    final store = await openStore();
    final tasks = [
      (
        label: '好模块',
        prepare: () async =>
            const SourceModule(id: 'ok', name: '好模块', token: 'ok'),
      ),
      (label: '坏模块', prepare: () async => throw AppFailure('接口版本不匹配')),
      (
        label: '另一个',
        prepare: () async =>
            const SourceModule(id: 'two', name: '另一个', token: 'two'),
      ),
    ];

    final result = await installPreparedModules(repo, store, tasks);

    expect(result, contains('已安装 2 个站源：好模块、另一个'));
    expect(result, contains('1 个失败'));
    expect(result, contains('坏模块'));
    expect(repo.installed, ['ok', 'two']);
  });

  test('批量安装：install 阶段失败也单独跳过', () async {
    final repo = _InstallRepo();
    final store = await openStore();
    final tasks = [
      (
        label: '坏token',
        prepare: () async =>
            const SourceModule(id: 'bad', name: '坏token', token: 'bad'),
      ),
      (
        label: '好模块',
        prepare: () async =>
            const SourceModule(id: 'ok', name: '好模块', token: 'ok'),
      ),
    ];

    final result = await installPreparedModules(repo, store, tasks);

    expect(result, contains('已安装 1 个站源'));
    expect(result, contains('1 个失败'));
    expect(repo.installed, ['ok']);
  });

  test('结构化结果：逐条记录成功/失败及明细', () async {
    final repo = _InstallRepo();
    final store = await openStore();
    final tasks = [
      (
        label: '好模块',
        prepare: () async =>
            const SourceModule(id: 'ok', name: '好模块', token: 'ok'),
      ),
      (label: '坏模块', prepare: () async => throw AppFailure('接口版本不匹配')),
    ];

    final result = await installPreparedModulesDetailed(repo, store, tasks);

    expect(result.entries.length, 2);
    expect(result.successCount, 1);
    expect(result.failureCount, 1);
    expect(result.entries[0].ok, isTrue);
    expect(result.entries[0].name, '好模块');
    expect(result.entries[0].id, 'ok');
    expect(result.entries[0].version, '');
    expect(result.entries[0].previous, '');
    expect(result.entries[0].description, '');
    expect(result.entries[0].adult, isFalse);
    expect(result.entries[1].ok, isFalse);
    expect(result.entries[1].name, '坏模块');
    expect(result.entries[1].detail, contains('接口版本不匹配'));
    expect(result.entries[1].id, '');
  });

  test('结构化结果：成功项携带版本/标识/介绍/限制级元信息', () async {
    final repo = _InstallRepo();
    final store = await openStore();
    final tasks = [
      (
        label: '限制级模块',
        prepare: () async => const SourceModule(
          id: 'ok',
          name: '限制级模块',
          token: 'ok',
          version: '2.0.19',
          description: '有码排行榜 · TOP250 · 分类齐全',
          adult: true,
        ),
      ),
    ];

    final result = await installPreparedModulesDetailed(repo, store, tasks);

    expect(result.entries.length, 1);
    expect(result.entries[0].ok, isTrue);
    expect(result.entries[0].version, '2.0.19');
    expect(result.entries[0].id, 'ok');
    expect(result.entries[0].description, '有码排行榜 · TOP250 · 分类齐全');
    expect(result.entries[0].adult, isTrue);
  });

  test('结构化结果：覆盖更新时携带更新前的版本', () async {
    final repo = _InstallRepo();
    final store = await openStore();
    final tasks = [
      (
        label: '更新模块',
        prepare: () async => const SourceModule(
          id: 'ok',
          name: '更新模块',
          token: 'ok',
          version: '1.0.1',
          installed: true,
          previous: '1.0.0',
        ),
      ),
    ];

    final result = await installPreparedModulesDetailed(repo, store, tasks);

    expect(result.entries.single.version, '1.0.1');
    expect(result.entries.single.previous, '1.0.0');
  });
}
