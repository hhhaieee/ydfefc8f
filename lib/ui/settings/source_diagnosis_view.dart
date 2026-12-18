import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../core_bridge.dart';
import '../../diary_service.dart';
import '../../local_store.dart';
import '../../models.dart';
import '../../resource_settings.dart';
import '../app_scope.dart';
import '../widgets/focus_ring.dart';
import '../widgets/proxy_dialog.dart';
import 'settings_rows.dart';
import '../../diagnostics/source_diagnosis.dart';

/// 我的 › 诊断 › 数据源诊断。逐源串行探测，定位卡在哪一步，支持关闭异常源。
/// 通过 [open] 以子页形式打开（由外层提供 Scaffold/AppBar），本身是纯内容 widget。
class SourceDiagnosisView extends StatefulWidget {
  const SourceDiagnosisView({
    super.key,
    required this.store,
    required this.open,
  });

  final LocalStore store;
  final void Function(String title, WidgetBuilder body) open;

  @override
  State<SourceDiagnosisView> createState() => _SourceDiagnosisViewState();
}

class _SourceDiagnosisViewState extends State<SourceDiagnosisView> {
  final Map<String, DiagnosisResult> _results = {};
  final Set<String> _selected = {};
  /// 被本页关闭、但仍留在列表里以便重新开启的源。
  final Set<String> _hiddenButShown = {};
  bool _running = false;
  bool _copied = false;
  /// 完整检测循环（串行）。验证后重测会等它跑完再执行，避免并发卡死。
  Future<void>? _detectTask;
  late SourceDiagnostics _diagnostics;
  /// 代理设置缓存，仅用于在诊断卡片上显示各源当前代理方式。
  ResourceSettings? _settings;
  /// 顶部搜索框：按模块名/标识过滤下方源列表。
  final TextEditingController _queryController = TextEditingController();
  String _query = '';

  @override
  void dispose() {
    _queryController.dispose();
    super.dispose();
  }

  AppRepository get _repository => AppScope.of(context).repository;

  /// 诊断对象：当前已开启的片源（顺序跟随首页片源顺序），
  /// 另外并入被本页关闭的源，方便一键重新开启。
  List<SourceSite> get _sources {
    final enabled = widget.store.sources.map((s) => s.id).toSet();
    final out = <SourceSite>[
      for (final site in SourceSite.values)
        if (enabled.contains(site.id) || _hiddenButShown.contains(site.id))
          site,
    ];
    for (final raw in _hiddenButShown) {
      final site = SourceSite.byId(raw);
      if (site.id == raw && site.available && !out.any((s) => s.id == raw)) {
        out.add(site);
      }
    }
    return out;
  }

  /// 按搜索关键字过滤后的可见源。空关键字时返回全部。
  List<SourceSite> get _visibleSources {
    final q = _query.trim().toLowerCase();
    if (q.isEmpty) return _sources;
    return _sources
        .where(
          (site) =>
              site.name.toLowerCase().contains(q) ||
              site.id.toLowerCase().contains(q) ||
              site.groupName.toLowerCase().contains(q),
        )
        .toList();
  }

  /// 可见源是否全部被选中（用于全选/全不选切换按钮）。
  bool get _allVisibleSelected {
    final visible = _visibleSources;
    return visible.isNotEmpty && visible.every((s) => _selected.contains(s.id));
  }

  /// 异常源只统计「不可用」（核心步骤失败）。「部分可用」仍可正常播放，
  /// 不进入批量关闭列表，避免误关还能用的源。
  List<SourceSite> get _failingSources => _sources.where((site) {
    final result = _results[site.id];
    return result != null &&
        result.done &&
        result.health == DiagnosisHealth.unavailable;
  }).toList();

  @override
  void initState() {
    super.initState();
    final version = AppScope.of(context).version;
    _diagnostics = SourceDiagnostics(_repository, version: version);
    // 默认全选。
    _selected.addAll(_sources.map((s) => s.id));
    _loadProxySettings();
    DiaryService.add('[诊断] 打开数据源诊断，共 ${_sources.length} 个片源');
  }

  /// 该源当前是否开启（本 App 内置源、插件源、采集站统一走站源开关）。
  bool _sourceOn(SourceSite site) => widget.store.sourceEnabled(site.id);

  /// 核心内置源（红果）恒开不可关。
  bool _canToggle(SourceSite site) => site.id != hongguoSourceId;

  Future<void> _setSource(SourceSite site, {required bool on}) async {
    try {
      await widget.store.setSourceEnabled(site.id, on);
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('无法切换片源：$error')));
      }
      return;
    }
    if (!mounted) return;
    setState(() {
      if (on) {
        _hiddenButShown.remove(site.id);
      } else {
        _hiddenButShown.add(site.id);
      }
    });
    DiaryService.add('[诊断] ${on ? '开启' : '关闭'}片源 ${site.name}');
  }

  Future<void> _loadProxySettings() async {
    if (!widget.store.profile.admin || widget.store.locked) return;
    try {
      final settings = await _repository.resourceSettings();
      if (!mounted) return;
      setState(() => _settings = settings);
    } catch (_) {
      // 读取失败不影响诊断主流程，按钮文案回退为「代理方式」。
    }
  }

  /// 该源组当前代理方式对应的显示文案。
  String _proxyModeLabel(SourceSite site) {
    final mode = _settings?.sourceProxies[site.groupId]?.mode ?? 'follow';
    return switch (mode) {
      'auto' => '自动',
      'direct' => '直连',
      'manual' => '手动代理',
      _ => '跟随全局',
    };
  }

  /// 诊断卡片上的代理方式按钮：弹出与「设置-代理」一致的单源代理选择，
  /// 改完后立即用新连接方式重测该源，方便换连接方式复测。
  Future<void> _pickProxyMode(SourceSite site) async {
    if (!widget.store.profile.admin || widget.store.locked) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('仅管理员可修改代理方式')));
      }
      return;
    }
    ResourceSettings settings;
    try {
      settings = await _repository.resourceSettings();
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('读取代理设置失败：$error')));
      }
      return;
    }
    if (!mounted) return;

    final proxy = settings.sourceProxies[site.groupId];
    final currentMode = proxy?.mode ?? 'follow';
    // 与「设置-代理」单模块卡片完全一致的整合弹窗：顶部选连接方式，仅
    // 选「手动代理」时展开地址输入 + 全局已存代理 + 打勾 + 行内 ping。
    // 保存即按新连接方式重测该源。
    Future<void> persist(ResourceSettings next, String label) async {
      try {
        await _repository.saveResourceSettings(next);
      } catch (error) {
        if (mounted) {
          ScaffoldMessenger.of(
            context,
          ).showSnackBar(SnackBar(content: Text('保存代理方式失败：$error')));
        }
        return;
      }
      if (!mounted) return;
      setState(() => _settings = next);
      DiaryService.add(
        '[诊断] ${site.name} 代理方式改为 $label，用新连接方式重测',
      );
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('已切换到「$label」，正在重测该源')),
      );
      _recheck(site);
    }

    await showDialog<void>(
      context: context,
      builder: (_) => ProxyDialog(
        title: '${site.groupName} · 代理方式',
        initial: proxy?.url ?? '',
        sourceProxyMode: currentMode,
        store: widget.store,
        sourceProxy: true,
        savedProxies: widget.store.savedProxies,
        onModeChanged: (mode) => persist(
          mode == 'follow'
              ? settings.withSourceProxy(site.groupId, null)
              : settings.withSourceProxy(site.groupId, SourceProxy(mode)),
          proxyModeLabels[mode] ?? mode,
        ),
        onSave: (address) async {
          await widget.store.addSavedProxy(address);
          await persist(
            settings.withSourceProxy(
              site.groupId,
              SourceProxy('manual', address),
            ),
            proxyModeLabels['manual'] ?? '手动代理',
          );
          // 单模块地址 ping 写独立状态，不覆盖「我的」页全局代理结果。
          await widget.store.refreshSourceProxyPing(address);
        },
        onEditSaved: (oldAddress, newAddress) async {
          await widget.store.replaceSavedProxy(oldAddress, newAddress);
          await persist(
            settings.withSourceProxy(
              site.groupId,
              SourceProxy('manual', newAddress),
            ),
            proxyModeLabels['manual'] ?? '手动代理',
          );
          await widget.store.refreshSourceProxyPing(newAddress);
        },
        // 与「设置-代理」一致：已存地址可打开详情并关闭/删除，删除作用于全局共享
        // 代理库（删一处处处生效）；若该源正在用该地址则回退「跟随全局」并重测。
        onDeleteSaved: (address) async {
          final action = await showDialog<String>(
            context: context,
            builder: (dialogContext) => AlertDialog(
              title: const Text('代理详情'),
              content: Text(address),
              actions: [
                FocusRing(
                  radius: 20,
                  child: TextButton(
                    onPressed: () => Navigator.pop(dialogContext),
                    child: const Text('关闭'),
                  ),
                ),
                FocusRing(
                  radius: 20,
                  child: FilledButton(
                    onPressed: () => Navigator.pop(dialogContext, 'delete'),
                    child: const Text('删除'),
                  ),
                ),
              ],
            ),
          );
          if (action != 'delete' || !context.mounted) return;
          await widget.store.removeSavedProxy(address);
          if (!context.mounted) return;
          if (proxy?.url == address) {
            await persist(
              settings.withSourceProxy(site.groupId, null),
              '跟随全局',
            );
          }
        },
      ),
    );
  }

  Future<void> _closeAllFailing() async {
    for (final site in _failingSources) {
      if (_canToggle(site) && _sourceOn(site)) {
        await _setSource(site, on: false);
      }
    }
    if (mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('已关闭全部异常源')));
    }
  }

  /// 检测完成后整理选中状态：成功/部分可用的源移出选中，仅「不可用」的保留选中。
  /// 这样再点「开始检测」就只复检刚才失败的源，不必重新全选。
  void _pruneSelectionAfterDetection(List<SourceSite> targets) {
    for (final site in targets) {
      final result = _results[site.id];
      if (result == null || !result.done) continue;
      if (result.health == DiagnosisHealth.unavailable) {
        _selected.add(site.id);
      } else {
        _selected.remove(site.id);
      }
    }
  }

  void _run() {
    if (_running) return;
    final targets = _sources.where((s) => _selected.contains(s.id)).toList();
    if (targets.isEmpty) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('请先选择要检测的片源')));
      return;
    }
    setState(() => _running = true);
    DiaryService.add('[诊断] 开始完整检测，${targets.length} 个片源');
    final task = _detectLoop(targets);
    _detectTask = task;
    task.whenComplete(() {
      if (mounted) {
        setState(() {
          _running = false;
          _pruneSelectionAfterDetection(targets);
        });
      }
      DiaryService.add('[诊断] 完整检测结束');
    });
  }

  /// 开始检测：对已选中的可见源只做「搜索/列表」一步，秒级出结果。
  /// 未选中任何源时弹提醒，不检测，避免误把全部源都跑一遍。
  void _quickRun() {
    if (_running) return;
    final visible = _visibleSources;
    if (visible.isEmpty) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('没有可检测的模块')));
      return;
    }
    final selected = visible.where((s) => _selected.contains(s.id)).toList();
    if (selected.isEmpty) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('请先选择要检测的片源')));
      return;
    }
    final targets = selected;
    setState(() {
      _running = true;
      for (final site in targets) {
        _results[site.id] = DiagnosisResult(running: true, mode: DiagnosisMode.standard);
      }
    });
    DiaryService.add('[诊断] 启动开始检测，${targets.length} 个片源');
    final task = _quickDetectLoop(targets);
    _detectTask = task;
    task.whenComplete(() {
      if (mounted) {
        setState(() {
          _running = false;
          _pruneSelectionAfterDetection(targets);
        });
      }
      DiaryService.add('[诊断] 开始检测结束');
    });
  }

  /// 开始检测：有限并发窗口（最多 4 个），完成一个补一个。
  /// 不能无限制全并发——几十个源同时跑脚本解析/网络请求会互抢 CPU 与带宽，
  /// 把本可 2 秒完成的重源（如一次返回数千条的分类接口）拖过 6 秒超时而误判不可用。
  /// 仍超时（多为并发争抢的偶发）的源，在负载回落后串行补测一次，兼顾快与准。
  Future<void> _quickDetectLoop(List<SourceSite> targets) async {
    const concurrency = 4;
    final queue = List<SourceSite>.from(targets);
    final timedOut = <SourceSite>[];

    Future<void> runOne(SourceSite site, {bool retry = false}) async {
      final result = await _diagnostics.quickProbe(site);
      // 只补测「连接超时」——其它失败（如模块明确报错）重测也是同样结果，白等 6 秒。
      if (!retry && result.steps.any((s) => s.info.contains('连接超时'))) {
        timedOut.add(site);
      }
      if (!mounted) return;
      setState(() => _results[site.id] = result);
      DiaryService.add('[诊断] 开始检测 ${site.name}：${result.summary}');
    }

    Future<void> worker() async {
      while (queue.isNotEmpty) {
        final site = queue.removeAt(0);
        await runOne(site);
      }
    }

    final workers = concurrency < targets.length ? concurrency : targets.length;
    await Future.wait(List.generate(workers, (_) => worker()));

    // 超时源在并发回落后串行补测一次，救回被拖慢的好源。
    for (final site in timedOut) {
      if (!mounted) return;
      setState(() {
        _results[site.id] = DiagnosisResult(
          running: true,
          mode: DiagnosisMode.standard,
        );
      });
      await runOne(site, retry: true);
    }
  }

  Future<void> _detectLoop(List<SourceSite> targets) async {
    for (final site in targets) {
      if (!mounted) return;
      setState(() {
        _results[site.id] = DiagnosisResult(
          running: true,
          mode: SourceDiagnostics.modeOf(site),
        );
      });
      final result = await _diagnostics.probe(site);
      if (!mounted) return;
      setState(() => _results[site.id] = result);
      DiaryService.add(
        '[诊断] ${site.name} ${result.summary}（${result.mode.label}）',
      );
    }
  }

  /// 验证通过后重测：等待主检测循环结束再执行，防止两个源并发检测卡死。
  void _recheck(SourceSite site) {
    final previous = _detectTask;
    final task = (() async {
      if (previous != null) await previous;
      if (!mounted) return;
      setState(() {
        _results[site.id] = DiagnosisResult(
          running: true,
          mode: SourceDiagnostics.modeOf(site),
        );
      });
      final result = await _diagnostics.probe(site);
      if (!mounted) return;
      setState(() => _results[site.id] = result);
      DiaryService.add('[诊断] ${site.name} 验证后重测：${result.summary}');
    })();
    _detectTask = task;
  }

  Future<void> _copyReport() async {
    final entries = _sources
        .where((s) => _results[s.id]?.done == true)
        .map((s) => MapEntry(s, _results[s.id]!));
    final text = _diagnostics.report(entries, DateTime.now());
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    setState(() => _copied = true);
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(const SnackBar(content: Text('诊断报告已复制')));
    Timer(const Duration(seconds: 2), () {
      if (mounted) setState(() => _copied = false);
    });
  }

  Future<void> _openVerify(String url) async {
    final uri = Uri.tryParse(url);
    if (uri == null) return;
    final opened = await launchUrl(uri, mode: LaunchMode.externalApplication)
        .catchError((_) => false);
    if (!opened && mounted) {
      await Clipboard.setData(ClipboardData(text: url));
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('无法打开浏览器，验证链接已复制')),
      );
    }
  }

  // 灰=未检测，主题色=检测中，绿=全通过，橙=部分可用，红=不可用。
  Color _dotColor(DiagnosisResult result, ColorScheme colors) {
    if (result.running) return colors.primary;
    return switch (result.health) {
      DiagnosisHealth.healthy => Colors.green,
      DiagnosisHealth.partial => Colors.orange,
      DiagnosisHealth.unavailable => colors.error,
      DiagnosisHealth.unknown => colors.outline,
    };
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return ListenableBuilder(
      listenable: widget.store,
      builder: (context, _) => ListView(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
        children: [
          _header(colors),
          if (_running) ...[
            const SizedBox(height: 12),
            Row(
              children: [
                SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: colors.primary,
                  ),
                ),
                const SizedBox(width: 10),
                Text(
                  '正在检测，开始检测约 6 秒、完整检测逐项需要更久…',
                  style: TextStyle(color: colors.onSurfaceVariant),
                ),
              ],
            ),
          ],
          const SizedBox(height: 12),
          if (_visibleSources.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 40),
              child: Center(
                child: Text(
                  '没有匹配的模块',
                  style: TextStyle(color: colors.onSurfaceVariant),
                ),
              ),
            ),
          for (final site in _visibleSources)
            _sourceCard(site, _results[site.id] ?? DiagnosisResult(), colors),
          const SizedBox(height: 8),
          Text(
            '深度A（核心主站）：会话/设备 → 搜索 → 搜索分页 → 详情 → 播放解析 → '
            '流参数 → 取流吞吐（前 512 KB）→ 榜单。\n'
            '深度B（第二主站）：搜索 → 详情 → 播放解析 → 流参数 → 取流吞吐 → 榜单。\n'
            '标准（其余源）：搜索/列表 → 详情 → 播放解析 → 媒体可达。',
            style: TextStyle(fontSize: 12, color: colors.onSurfaceVariant),
          ),
        ],
      ),
    );
  }

  Widget _header(ColorScheme colors) {
    final hasResults = _results.values.any((r) => r.done);
    final visible = _visibleSources;
    final selectedVisible = visible
        .where((s) => _selected.contains(s.id))
        .length;
    return SettingsCard(
      children: [
        Padding(
          padding: const EdgeInsets.all(14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Wrap(
                spacing: 8,
                runSpacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  FilledButton.icon(
                    onPressed: _running ? null : _quickRun,
                    icon: const Icon(Icons.bolt_rounded),
                    label: Text(_running ? '检测中…' : '开始检测'),
                  ),
                  OutlinedButton.icon(
                    onPressed: _running ? null : _run,
                    icon: const Icon(Icons.fact_check_rounded),
                    label: const Text('完整检测'),
                  ),
                  OutlinedButton.icon(
                    onPressed: hasResults ? _copyReport : null,
                    icon: const Icon(Icons.copy_all_outlined),
                    label: Text(_copied ? '已复制' : '复制报告'),
                  ),
                  if (!_running && _failingSources.isNotEmpty)
                    OutlinedButton.icon(
                      onPressed: _closeAllFailing,
                      icon: const Icon(Icons.block_outlined),
                      label: const Text('关闭异常源'),
                      style: OutlinedButton.styleFrom(
                        foregroundColor: colors.error,
                      ),
                    ),
                  if (!_running)
                    TextButton(
                      onPressed: () => setState(() {
                        if (_allVisibleSelected) {
                          _selected.removeAll(visible.map((s) => s.id));
                        } else {
                          _selected.addAll(visible.map((s) => s.id));
                        }
                      }),
                      child: Text(_allVisibleSelected ? '全不选' : '全选'),
                    ),
                ],
              ),
              const SizedBox(height: 10),
              TextField(
                controller: _queryController,
                onChanged: (value) => setState(() => _query = value),
                decoration: InputDecoration(
                  hintText: '搜索模块名称或标识',
                  prefixIcon: const Icon(Icons.search_rounded),
                  isDense: true,
                  contentPadding: const EdgeInsets.symmetric(vertical: 10),
                  suffixIcon: _query.isEmpty
                      ? null
                      : IconButton(
                          icon: const Icon(Icons.close_rounded),
                          tooltip: '清空搜索',
                          onPressed: () {
                            _queryController.clear();
                            setState(() => _query = '');
                          },
                        ),
                ),
              ),
              const SizedBox(height: 8),
              Text(
                '已选 $selectedVisible/${visible.length} 个片源 · 点条目可单选/取消 · '
                '「开始检测」约 6 秒看能否取到列表，「完整检测」逐项定位问题',
                style: TextStyle(fontSize: 12, color: colors.onSurfaceVariant),
              ),
              if (!_running && _failingSources.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: Text(
                    '发现 ${_failingSources.length} 个异常源，可点「关闭异常源」批量关闭，'
                    '或在下方单独开关',
                    style: TextStyle(fontSize: 12, color: colors.error),
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _sourceCard(SourceSite site, DiagnosisResult result, ColorScheme colors) {
    final isOn = _selected.contains(site.id);
    final failing = result.health == DiagnosisHealth.unavailable;
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: SettingsCard(
        children: [
          Opacity(
            opacity: isOn || _running ? 1 : 0.5,
            child: TileFocus(
              builder: (focusNode) => ListTile(
                focusNode: focusNode,
                onTap: _running
                    ? null
                    : () => setState(() {
                        if (isOn) {
                          _selected.remove(site.id);
                        } else {
                          _selected.add(site.id);
                        }
                      }),
                leading: Container(
                  width: 12,
                  height: 12,
                  decoration: BoxDecoration(
                    color: _dotColor(result, colors),
                    shape: BoxShape.circle,
                  ),
                ),
                title: Row(
                  children: [
                    Expanded(
                      child: Text(
                        site.name,
                        style: const TextStyle(fontWeight: FontWeight.w600),
                      ),
                    ),
                    Text(
                      result.summary,
                      style: TextStyle(
                        fontSize: 12,
                        color: switch (result.health) {
                          DiagnosisHealth.healthy => Colors.green,
                          DiagnosisHealth.partial => Colors.orange,
                          DiagnosisHealth.unavailable => colors.error,
                          DiagnosisHealth.unknown => colors.onSurfaceVariant,
                        },
                      ),
                    ),
                    if (!_running)
                      Icon(
                        isOn
                            ? Icons.check_circle_rounded
                            : Icons.radio_button_unchecked,
                        color: isOn ? colors.primary : colors.onSurfaceVariant,
                        size: 20,
                      ),
                  ],
                ),
                subtitle: Text(
                  '${SourceDiagnostics.modeOf(site).label}检测 · '
                  '${site.groupName}',
                  style: TextStyle(fontSize: 11, color: colors.onSurfaceVariant),
                ),
              ),
            ),
          ),
          if (failing && !_running) _sourceToggle(site, colors),
          if (result.steps.isNotEmpty) ...[
            const Divider(indent: 16, endIndent: 16, height: 1),
            for (final step in result.steps) _stepRow(step, colors),
          ],
          if (failing && !_running && result.verifyUrl != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
              child: OutlinedButton.icon(
                onPressed: () => _openVerify(result.verifyUrl!),
                icon: const Icon(Icons.verified_user_outlined),
                label: const Text('去验证后重测'),
                style: OutlinedButton.styleFrom(foregroundColor: colors.primary),
              ),
            ),
          if (failing && !_running && result.verifyUrl == null)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
              child: TextButton.icon(
                onPressed: () => _recheck(site),
                icon: const Icon(Icons.refresh),
                label: const Text('重新检测该源'),
              ),
            ),
        ],
      ),
    );
  }

  Widget _sourceToggle(SourceSite site, ColorScheme colors) {
    final on = _sourceOn(site);
    // 「已开启 · 点此关闭该源」同一行的代理方式按钮：显示当前方式，
    // 点击可换连接方式并自动重测该源。
    final proxyButton = TextButton.icon(
      onPressed: _running ? null : () => _pickProxyMode(site),
      icon: const Icon(Icons.language_rounded, size: 16),
      label: Text('代理 · ${_proxyModeLabel(site)}'),
      style: TextButton.styleFrom(
        visualDensity: VisualDensity.compact,
        padding: const EdgeInsets.symmetric(horizontal: 8),
        minimumSize: Size.zero,
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      ),
    );
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
      child: _canToggle(site)
          ? Row(
              children: [
                Expanded(
                  child: GestureDetector(
                    onTap: _running ? null : () => _setSource(site, on: !on),
                    child: Text(
                      on ? '已开启 · 点此关闭该源' : '已关闭 · 点此重新开启',
                      style: TextStyle(
                        fontSize: 12,
                        color: colors.onSurfaceVariant,
                      ),
                    ),
                  ),
                ),
                proxyButton,
                Switch(
                  value: on,
                  onChanged: _running ? null : (value) => _setSource(site, on: value),
                ),
              ],
            )
          : Row(
              children: [
                const Icon(Icons.lock_outline, size: 14),
                const SizedBox(width: 6),
                Text(
                  '核心内置源，不可关闭',
                  style: TextStyle(fontSize: 12, color: colors.onSurfaceVariant),
                ),
                const Spacer(),
                proxyButton,
              ],
            ),
    );
  }

  Widget _stepRow(DiagnosisStep step, ColorScheme colors) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(
            step.ok ? Icons.check_circle_rounded : Icons.cancel_rounded,
            size: 16,
            color: step.ok ? Colors.green : colors.error,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        step.essential ? step.name : '${step.name}（参考）',
                        style: const TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    Text(
                      '${step.ms}ms',
                      style: TextStyle(
                        fontSize: 11,
                        color: colors.onSurfaceVariant,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 2),
                Text(
                  step.info,
                  style: TextStyle(fontSize: 11, color: colors.onSurfaceVariant),
                ),
                if (!step.ok && step.kind != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Text(
                      '→ ${step.kind!.advice}',
                      style: TextStyle(
                        fontSize: 11,
                        color: colors.primary,
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
