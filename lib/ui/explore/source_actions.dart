import 'package:flutter/material.dart';

import '../../app_language.dart';
import '../../local_store.dart';
import '../../models.dart';
import '../app_scope.dart';
import '../search/search_page.dart';
import '../modules/modules_page.dart';
import '../shell/app_shell.dart';
import '../widgets/choice_panel.dart';

Future<void> pickSource(BuildContext anchor, LocalStore store) async {
  // iPad 大屏：站源面板统一从右侧 dialog 弹出，不依赖锚点控件的 RenderBox。
  // 首页星球球有两处入口（切换站源传球自身 anchor、更多站源传页面 Scaffold
  // context），后者是全屏锚点，走锚定面板会算出高度 0 导致「点击无反应」。
  // 改用 dialog 后两处都可靠；phone/television 分支不受影响。
  final wide = AppScope.formFactorOf(anchor) == FormFactor.pad;
  final value = await showChoicePanel<String>(
    context: anchor,
    title: tr('全部站源'),
    options: [
      for (final source in store.sources) ChoiceOption(source.id, source.name),
    ],
    selected: store.source,
    grid: ChoiceGrid.sources,
    useDialog: wide,
    action: store.profile.admin
        ? (
            label: tr('管理站源'),
            icon: Icons.tune_rounded,
            onPressed: () =>
                openPage<void>(anchor, (_) => ModulesPage(store: store)),
          )
        : null,
  );
  if (value == null || value == store.source) return;
  try {
    await store.setSource(value);
  } catch (_) {
    if (!anchor.mounted) return;
    ScaffoldMessenger.maybeOf(
      anchor,
    )?.showSnackBar(SnackBar(content: Text(tr('未能切换站源，请重试'))));
  }
}

Future<void> openSearch(
  BuildContext context,
  LocalStore store,
  SourceSite source, {
  String query = '',
}) => openPage<void>(
  context,
  (_) => SearchPage(store: store, source: source, query: query),
);
