import 'package:flutter/material.dart';

import '../../core_bridge.dart';
import '../../local_store.dart';
import '../../models.dart';
import '../../source_modules.dart';
import '../app_scope.dart';
import '../widgets/focus_ring.dart';

Future<String?> applyModuleInstall(
  AppRepository repository,
  LocalStore store,
  SourceModule module, {
  bool enable = true,
}) async {
  final id = await repository.installModule(module.token);
  if (enable && !module.installed) {
    await store.setSourceEnabled(id, true);
  }
  final site = SourceSite.byId(id);
  if (site.devices && !await repository.sourceDevices(id)) {
    try {
      if (!await repository.sourceDevices(id, register: true)) {
        throw AppFailure('设备注册未完成');
      }
    } catch (failure) {
      return '${module.name} 已安装，但$failure；下次打开应用时会再次注册';
    }
  }
  return null;
}

Future<String> installIndexedModules(
  AppRepository repository,
  LocalStore store,
  List<ModuleIndexEntry> entries, {
  bool enable = true,
  bool baibao = false,
}) async {
  final failures = <String>[];
  final notices = <String>[];
  for (final entry in entries) {
    try {
      final warning = await applyModuleInstall(
        repository,
        store,
        await repository.prepareModule(
          indexed: entry.id,
          bundled: entry.bundled,
          baibao: baibao,
        ),
        enable: enable,
      );
      if (warning != null) notices.add(warning);
    } catch (failure) {
      failures.add('${entry.name}：$failure');
    }
  }
  return [
    '已安装 ${entries.length - failures.length} 个站源',
    if (failures.isNotEmpty) '${failures.length} 个失败：${failures.join('；')}',
    ...notices,
  ].join('，');
}

/// 手动批量安装的单条结果。
typedef InstallOutcomeEntry = ({String name, String detail, bool ok});

/// 手动批量安装的结构化结果，供结果面板逐条展示。
class BatchInstallOutcome {
  BatchInstallOutcome(this.entries);

  final List<InstallOutcomeEntry> entries;

  int get successCount => entries.where((entry) => entry.ok).length;
  int get failureCount => entries.length - successCount;
}

/// 手动批量安装：prepare 任务逐个准备、安装，单个失败不影响其余。
/// label 用于失败提示（本地文件名或下载地址）。返回结构化结果供面板展示。
Future<BatchInstallOutcome> installPreparedModulesDetailed(
  AppRepository repository,
  LocalStore store,
  List<({String label, Future<SourceModule> Function() prepare})> tasks, {
  bool enable = true,
}) async {
  final entries = <InstallOutcomeEntry>[];
  for (final task in tasks) {
    try {
      final module = await task.prepare();
      final warning = await applyModuleInstall(
        repository,
        store,
        module,
        enable: enable,
      );
      entries.add((
        name: module.name,
        detail:
            warning ??
            '${module.id}${module.version.isEmpty ? '' : ' · v${module.version}'}',
        ok: true,
      ));
    } catch (failure) {
      entries.add((name: task.label, detail: '$failure', ok: false));
    }
  }
  return BatchInstallOutcome(entries);
}

/// 手动批量安装：prepare 任务逐个准备、安装，单个失败不影响其余，最后汇总。
/// label 用于失败提示（本地文件名或下载地址）。返回一句话汇总（兼容文本提示场景）。
Future<String> installPreparedModules(
  AppRepository repository,
  LocalStore store,
  List<({String label, Future<SourceModule> Function() prepare})> tasks, {
  bool enable = true,
}) async {
  final result = await installPreparedModulesDetailed(
    repository,
    store,
    tasks,
    enable: enable,
  );
  final installed = result.entries
      .where((entry) => entry.ok)
      .map((entry) => entry.name)
      .toList();
  final failures = result.entries
      .where((entry) => !entry.ok)
      .map((entry) => '${entry.name}：${entry.detail}')
      .toList();
  return [
    if (installed.isNotEmpty)
      '已安装 ${installed.length} 个站源：${installed.join('、')}',
    if (failures.isNotEmpty) '${failures.length} 个失败：${failures.join('；')}',
  ].join('，');
}

/// 弹出批量安装结果面板：逐条成功/失败，默认约 4 条高度，可下滑看更多，右上角关闭。
Future<void> showBatchInstallResult(
  BuildContext context,
  BatchInstallOutcome result,
) async {
  final colors = Theme.of(context).colorScheme;
  await showDialog<void>(
    context: context,
    builder: (context) => AlertDialog(
      titlePadding: const EdgeInsets.fromLTRB(24, 20, 12, 12),
      title: Row(
        children: [
          Expanded(
            child: Text(
              '安装完成：成功 ${result.successCount} 个 · 失败 ${result.failureCount} 个',
            ),
          ),
          IconButton(
            tooltip: '关闭',
            icon: const Icon(Icons.close_rounded),
            onPressed: () => Navigator.pop(context),
          ),
        ],
      ),
      contentPadding: const EdgeInsets.fromLTRB(0, 0, 0, 8),
      content: SizedBox(
        width: double.maxFinite,
        // 每条约 66px，最多显示 4 条；少于 4 条按实际高度贴合，超出可下滑。
        height: result.entries.isEmpty
            ? 0
            : (result.entries.length > 4 ? 4 : result.entries.length) * 66.0,
        child: ListView.separated(
          padding: const EdgeInsets.symmetric(horizontal: 8),
          itemCount: result.entries.length,
          separatorBuilder: (_, _) => const Divider(height: 1),
          itemBuilder: (context, index) {
            final entry = result.entries[index];
            return ListTile(
              leading: Icon(
                entry.ok
                    ? Icons.check_circle_rounded
                    : Icons.error_outline_rounded,
                color: entry.ok ? colors.primary : colors.error,
              ),
              title: Text(
                entry.name,
                style: const TextStyle(fontWeight: FontWeight.w600),
              ),
              subtitle: Text(entry.detail),
            );
          },
        ),
      ),
      actions: [
        FocusRing(
          radius: 20,
          child: FilledButton(
            autofocus: true,
            onPressed: () => Navigator.pop(context),
            child: const Text('完成'),
          ),
        ),
      ],
    ),
  );
}

Future<void> offerRestoredModules(
  BuildContext context,
  LocalStore store,
) async {
  final wanted = store.takeRestoredModules();
  if (wanted.isEmpty || !store.profile.admin || store.locked) return;
  final repository = AppScope.of(context).repository;
  final messenger = ScaffoldMessenger.of(context);
  final List<ModuleIndexEntry> entries;
  final List<String> unknown;
  try {
    final installed = {
      for (final module in await repository.modules()) module.id,
    };
    final latest = <String, ModuleIndexEntry>{};
    for (final entry in (await repository.moduleIndex()).entries) {
      final current = latest[entry.id];
      if (current == null ||
          isNewerModuleVersion(entry.version, current.version)) {
        latest[entry.id] = entry;
      }
    }
    final missing = [
      for (final id in wanted)
        if (!installed.contains(id)) id,
    ];
    entries = [for (final id in missing) ?latest[id]];
    unknown = [
      for (final id in missing)
        if (!latest.containsKey(id)) id,
    ];
  } catch (failure) {
    messenger.showSnackBar(
      SnackBar(content: Text('无法读取模块仓库，备份里的模块未安装：$failure')),
    );
    return;
  }
  if (entries.isEmpty || !context.mounted) return;
  final accepted = await showDialog<bool>(
    context: context,
    builder: (_) => BatchInstallDialog(
      entries: entries,
      title: '安装备份里的模块？',
      message: [
        '备份里有 ${entries.length} 个模块本机还没有安装，安装后按备份里的站源开关启用。',
        if (unknown.isNotEmpty) '另有 ${unknown.length} 个模块不在仓库里，需要手动安装。',
      ].join(''),
    ),
  );
  if (accepted != true) return;
  messenger.showSnackBar(SnackBar(content: Text('正在安装 ${entries.length} 个模块')));
  final summary = await installIndexedModules(
    repository,
    store,
    entries,
    enable: false,
  );
  messenger.showSnackBar(SnackBar(content: Text(summary)));
}

class BatchInstallDialog extends StatelessWidget {
  const BatchInstallDialog({
    super.key,
    required this.entries,
    required this.title,
    required this.message,
  });
  final List<ModuleIndexEntry> entries;
  final String title;
  final String message;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final adult = entries.where((entry) => entry.adult).length;
    return AlertDialog(
      title: Text(title),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: 8,
          children: [
            Text(message),
            const Text('各站源可访问的域名和功能，安装后可在「已安装」里查看。'),
            for (final entry in entries)
              Row(
                spacing: 8,
                children: [
                  Expanded(child: Text('${entry.name} · ${entry.version}')),
                  if (entry.adult)
                    Text('限制级', style: TextStyle(color: colors.error)),
                ],
              ),
            if (adult > 0)
              Text('包含 $adult 个限制级站源。', style: TextStyle(color: colors.error)),
            const Text('安装失败的会跳过，完成后提示结果。'),
          ],
        ),
      ),
      actions: [
        FocusRing(
          radius: 20,
          child: TextButton(
            autofocus: true,
            onPressed: () => Navigator.pop(context, false),
            child: const Text('取消'),
          ),
        ),
        FocusRing(
          radius: 20,
          child: FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('全部安装'),
          ),
        ),
      ],
    );
  }
}
