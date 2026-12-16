import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core_bridge.dart';
import '../../download_converter.dart';
import '../../merge_queue.dart';
import '../../download_overview.dart';
import '../../local_store.dart';
import '../actor/actor_page.dart';
import '../app_scope.dart';
import '../downloads/downloads_page.dart';
import '../modules/modules_page.dart';
import '../settings/settings_page.dart';
import '../settings/settings_sections.dart';
import '../shell/app_shell.dart';
import '../widgets/focus_ring.dart';
import '../widgets/group_card.dart';
import '../widgets/page_header.dart';

class MinePage extends StatelessWidget {
  const MinePage({
    super.key,
    required this.store,
    required this.downloads,
    required this.converter,
    required this.merges,
    required this.entryFocus,
    required this.onExitUp,
  });
  final LocalStore store;
  final DownloadOverview downloads;
  final DownloadConverter converter;
  final MergeQueue merges;
  final FocusNode entryFocus;
  final VoidCallback onExitUp;

  @override
  Widget build(BuildContext context) => Scaffold(
    body: SafeArea(
      bottom: false,
      child: ListenableBuilder(
        listenable: store,
        builder: (context, _) => switch (AppScope.formFactorOf(context)) {
          FormFactor.phone => _phone(context),
          FormFactor.pad || FormFactor.window => _wide(context),
          FormFactor.television => _television(context),
        },
      ),
    ),
  );

  void _openDownloads(BuildContext context) => openPage<void>(
    context,
    (_) => DownloadsPage(
      store: store,
      downloads: downloads,
      converter: converter,
      merges: merges,
    ),
  );

  void _openModules(BuildContext context) =>
      openPage<void>(context, (_) => ModulesPage(store: store));

  void _openActor(BuildContext context) =>
      openPage<void>(context, (_) => ActorPage(store: store));

  Future<void> _openGroup(BuildContext context, SettingsGroup group) =>
      openSettingsGroup(context, store, group);

  Widget _entries(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    spacing: 12,
    children: [
      GroupCard(
        children: [
          for (final group in const [
            SettingsGroup.appearance,
            SettingsGroup.playback,
            SettingsGroup.danmaku,
          ])
            SettingsTile(
              icon: group.icon,
              title: group.label,
              onTap: () => _openGroup(context, group),
            ),
        ],
      ),
      GroupCard(
        children: [
          SettingsTile(
            icon: Icons.person_outline,
            title: '演员',
            onTap: () => _openActor(context),
          ),
          SettingsTile(
            icon: Icons.download_rounded,
            title: '下载',
            onTap: () => _openDownloads(context),
          ),
          SettingsTile(
            icon: Icons.extension_outlined,
            title: '模块',
            onTap: () => _openModules(context),
          ),
        ],
      ),
      GroupCard(
        children: [
          ProxyQuickToggle(
            store: store,
            repository: AppScope.of(context).repository,
            onOpen: () => _openGroup(context, SettingsGroup.proxy),
          ),
          SettingsTile(
            icon: SettingsGroup.diagnostics.icon,
            title: SettingsGroup.diagnostics.label,
            onTap: () => _openGroup(context, SettingsGroup.diagnostics),
          ),
        ],
      ),
      GroupCard(
        children: [
          SettingsTile(
            icon: SettingsGroup.about.icon,
            title: SettingsGroup.about.label,
            onTap: () => _openGroup(context, SettingsGroup.about),
          ),
        ],
      ),
    ],
  );

  Widget _phone(BuildContext context) => ListView(
    padding: EdgeInsets.only(bottom: MediaQuery.paddingOf(context).bottom + 16),
    children: [
      const PageHeader(title: '我的'),
      Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16),
        child: _entries(context),
      ),
    ],
  );

  Widget _wide(BuildContext context) => ListView(
    padding: const EdgeInsets.only(bottom: 32),
    children: [
      const PageHeader(title: '我的'),
      Padding(
        padding: const EdgeInsets.fromLTRB(24, 8, 24, 0),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 760),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 16,
            children: [_entries(context)],
          ),
        ),
      ),
    ],
  );

  Widget _television(BuildContext context) {
    final page = SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(
        televisionInset,
        14,
        televisionInset,
        27,
      ),
      child: ConstrainedBox(
        constraints: BoxConstraints(
          minHeight: MediaQuery.sizeOf(context).height - televisionInset - 41,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisAlignment: MainAxisAlignment.center,
          spacing: 22,
          children: [
            Row(
              spacing: 20,
              children: [
                Expanded(
                  child: _TelevisionEntry(
                    icon: Icons.download_rounded,
                    primary: true,
                    focusNode: entryFocus,
                    title: '下载',
                    subtitle: '下载任务、下载设置与存储',
                    onTap: () => _openDownloads(context),
                  ),
                ),
                Expanded(
                  child: _TelevisionEntry(
                    icon: Icons.extension_outlined,
                    title: '模块',
                    subtitle: '安装与管理站源',
                    onTap: () => _openModules(context),
                  ),
                ),
                Expanded(
                  child: _TelevisionEntry(
                    icon: Icons.settings_outlined,
                    title: '设置',
                    subtitle: '外观、播放、弹幕、代理与诊断',
                    onTap: () => openPage<void>(
                      context,
                      (_) => SettingsPage(store: store),
                    ),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onKeyEvent: (_, event) {
        if (event is KeyUpEvent ||
            event.logicalKey != LogicalKeyboardKey.arrowUp) {
          return KeyEventResult.ignored;
        }
        final moved = FocusManager.instance.primaryFocus?.focusInDirection(
          TraversalDirection.up,
        );
        if (moved != true) onExitUp();
        return KeyEventResult.handled;
      },
      child: page,
    );
  }
}

class _TelevisionEntry extends StatelessWidget {
  const _TelevisionEntry({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.onTap,
    this.primary = false,
    this.focusNode,
  });
  final IconData icon;
  final String title;
  final String subtitle;
  final VoidCallback onTap;
  final bool primary;
  final FocusNode? focusNode;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return FocusRing(
      radius: 20,
      scale: 1,
      child: Material(
        color: colors.surfaceContainer,
        borderRadius: BorderRadius.circular(20),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          focusNode: focusNode,
          focusColor: Colors.transparent,
          onTap: onTap,
          child: SizedBox(
            height: 84,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 20),
              child: Row(
                spacing: 16,
                children: [
                  Container(
                    width: 48,
                    height: 48,
                    decoration: BoxDecoration(
                      color: primary
                          ? colors.primaryContainer
                          : colors.secondaryContainer,
                      shape: BoxShape.circle,
                    ),
                    child: Icon(
                      icon,
                      size: primary ? 26 : 24,
                      color: primary
                          ? colors.onPrimaryContainer
                          : colors.onSecondaryContainer,
                    ),
                  ),
                  Expanded(
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      spacing: 2,
                      children: [
                        Text(
                          title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 17,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        Text(
                          subtitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 14,
                            color: colors.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 我的页「代理」行：点标题进入代理设置，右侧开关一键在「直连」与
/// 「手动代理里已填的地址」之间切换（仅管理员）。
class ProxyQuickToggle extends StatefulWidget {
  const ProxyQuickToggle({
    super.key,
    required this.store,
    required this.repository,
    required this.onOpen,
  });
  final LocalStore store;
  final AppRepository repository;
  final Future<void> Function() onOpen;

  @override
  State<ProxyQuickToggle> createState() => _ProxyQuickToggleState();
}

class _ProxyQuickToggleState extends State<ProxyQuickToggle> {
  bool _on = false;
  String _mode = 'auto';
  bool _busy = false;

  bool get _admin => widget.store.profile.admin && !widget.store.locked;

  @override
  void initState() {
    super.initState();
    widget.store.mineTabTick.addListener(_onMineTab);
    _load();
  }

  @override
  void dispose() {
    widget.store.mineTabTick.removeListener(_onMineTab);
    super.dispose();
  }

  /// 每次点击「我的」菜单：代理开关打开时重新 ping 一次检测地址。
  /// 打开代理开关本身也会经 _toggle → _load → _ping 立即测一次。
  void _onMineTab() {
    if (_on) unawaited(_ping());
  }

  Future<void> _ping() async {
    try {
      final settings = await widget.repository.resourceSettings();
      if (settings.proxyMode != 'manual' || settings.proxyUrl.isEmpty) return;
      await widget.store.refreshProxyPing(settings.proxyUrl);
    } catch (_) {
      // 读取设置失败时保留上次结果，不打断开关交互。
    }
  }

  Future<void> _load() async {
    try {
      final settings = await widget.repository.resourceSettings();
      if (!mounted) return;
      setState(() {
        _mode = settings.proxyMode;
        _on = settings.proxyMode == 'manual' && settings.proxyUrl.isNotEmpty;
      });
      // 首次进入「我的」且代理开关打开时，也测一次，避免红色提醒迟迟不出现。
      if (_on) await _ping();
    } catch (_) {
      if (mounted) setState(() => _on = false);
    }
  }

  Future<void> _toggle(bool value) async {
    if (_busy || !_admin) return;
    setState(() => _busy = true);
    try {
      final settings = await widget.repository.resourceSettings();
      if (!value) {
        // 关闭开关回到默认「自动」模式，而不是直连。
        await widget.repository.saveResourceSettings(
          settings.copyWith(proxyMode: 'auto'),
        );
        if (mounted) setState(() => _mode = 'auto');
      } else if (settings.proxyUrl.isEmpty) {
        // 未填过手动代理地址：引导去代理设置页填写。
        if (mounted) {
          ScaffoldMessenger.of(
            context,
          ).showSnackBar(SnackBar(content: Text('请先在代理设置里填好代理地址')));
          await widget.onOpen();
        }
      } else {
        await widget.repository.saveResourceSettings(
          settings.copyWith(proxyMode: 'manual'),
        );
        if (mounted) setState(() => _mode = 'manual');
      }
      // 统一以底层真实配置为准刷新，避免开关与实际代理方式不一致。
      if (mounted) await _load();
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('代理切换失败，请重试')));
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final result = widget.store.proxyPingResult;
    // ping 只改变开关里的白色圆点：成功绿、失败红；外围椭圆保持主题色不变。
    final Color? thumbColor = !_on || result == null
        ? null
        : result.ok
            ? Colors.green
            : Colors.red;
    return SettingsTile(
      icon: SettingsGroup.proxy.icon,
      title: SettingsGroup.proxy.label,
      subtitle: _on
          ? switch (result) {
              null => '已开启手动代理',
              final r when r.ok => '代理已连接 · ${r.latencyLabel}',
              _ => '代理连接失败 · ${result.message}',
            }
          : switch (_mode) {
              'direct' => '直连',
              'manual' => '手动代理',
              _ => '自动',
            },
      trailing: Switch(
        value: _on,
        onChanged: _admin ? _toggle : null,
        // 只改白色圆点颜色；椭圆轨道显式固定为主题色，避免 M3 依据 thumb 颜色把轨道一起染色。
        activeThumbColor: thumbColor,
        activeTrackColor: Theme.of(context).colorScheme.primary,
      ),
      onTap: () async {
        // 在代理设置页改了连接方式后返回，重新读取真实状态，避免开关不同步。
        await widget.onOpen();
        if (mounted) await _load();
      },
    );
  }
}
