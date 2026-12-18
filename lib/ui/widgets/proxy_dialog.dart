import 'dart:async';

import 'package:flutter/material.dart';

import '../../app_language.dart';
import '../../local_store.dart';
import 'focus_ring.dart';
import 'form_text_field.dart';

/// 校验代理地址是否合规（与 Go 层 validateProxy 对齐并加严 host）：
/// - scheme 必须是 http/https/socks5/socks5h；
/// - host 必须是完整 IPv4（4 段、每段 0-255）或合法域名；
/// - 不能有 query/fragment，path 只能为空或 '/'；
/// - 端口若有必须在 1-65535。
///
/// 供全局代理弹窗、单模块代理弹窗、数据源诊断卡片共用，决定「保存」按钮是否可用。
bool isValidProxyAddress(String raw) {
  final value = raw.trim();
  if (value.isEmpty) return false;
  final uri = Uri.tryParse(value);
  if (uri == null) return false;
  const schemes = {'http', 'https', 'socks5', 'socks5h'};
  if (!schemes.contains(uri.scheme.toLowerCase())) return false;
  if (uri.hasQuery || uri.hasFragment) return false;
  final path = uri.path;
  if (path.isNotEmpty && path != '/') return false;
  final host = uri.host.toLowerCase();
  if (host.isEmpty) return false;
  // 纯数字+点的 host 必须是完整 IPv4（4 段、每段 0-255），否则视为残缺 IP 拒绝。
  final looksLikeIp = RegExp(r'^[\d.]+$').hasMatch(host);
  final ipv4 = RegExp(r'^\d{1,3}(\.\d{1,3}){3}$').hasMatch(host);
  if (looksLikeIp) {
    if (!ipv4) return false;
    for (final part in host.split('.')) {
      final n = int.tryParse(part);
      if (n == null || n < 0 || n > 255) return false;
    }
  } else {
    // 域名：允许字母/数字/连字符，各标签以字母数字开头结尾，至少一个点或 localhost。
    if (host != 'localhost') {
      final domain = RegExp(
        r'^(?=.{1,253}$)([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)(\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)+$',
      );
      if (!domain.hasMatch(host)) return false;
    }
  }
  if (uri.hasPort && (uri.port < 1 || uri.port > 65535)) return false;
  return true;
}

/// 连接方式文案（跟随全局 / 自动 / 直连 / 手动代理）。
Map<String, String> get proxyModeLabels => {
  'follow': tr('跟随全局'),
  'auto': tr('自动'),
  'direct': tr('直连'),
  'manual': tr('手动代理'),
};

/// 共享的代理地址 / 单模块代理整合弹窗。
///
/// 全局代理入口：只传 [initial] + [store] + 已存代理相关回调，地址区始终显示。
/// 单模块 / 数据源诊断入口：额外传 [sourceProxyMode] 显示顶部「连接方式」，
/// 且仅在选中「手动代理」时展开地址区。
/// 详情见各回调注释；不传回调时保存即关闭并返回地址（纯输入场景）。
class ProxyDialog extends StatefulWidget {
  const ProxyDialog({
    super.key,
    required this.initial,
    this.store,
    this.onSave,
    this.onEditSaved,
    this.onDeleteSaved,
    this.savedProxies = const [],
    this.sourceProxy = false,
    this.title,
    this.sourceProxyMode,
    this.onModeChanged,
  });

  final String initial;

  /// 传入后，打开弹窗即对「当前选中的代理地址」ping 一次并展示速度。
  final LocalStore? store;

  /// 传入后，点「保存」校验合规即执行保存 + ping，但弹窗不关闭，便于当场看新地址速度。
  /// 不传则保持原行为：保存即关闭弹窗并返回地址（添加代理 / 单站源代理两处）。
  final Future<void> Function(String address)? onSave;

  /// 编辑「已存代理」某一条时传入（原地址 + 新地址）。用于选中已存地址后改写再保存的场景：
  /// 就地替换该条而不是新增一条。未传或不是编辑态时回退到 [onSave]。
  final Future<void> Function(String oldAddress, String newAddress)? onEditSaved;

  /// 可复用的已存代理地址；点选后填入输入框（供单模块代理弹窗复用全局已存地址）。
  final List<String> savedProxies;

  /// 删除某个已存代理地址（带确认）。传入后「已存代理」列表显示详情/删除入口。
  final Future<void> Function(String address)? onDeleteSaved;

  /// true 表示这是单模块手动代理弹窗：ping 用独立的单模块状态，
  /// 读写 sourceProxyPingResult，不覆盖「我的」开关显示的全局代理 ping 结果。
  final bool sourceProxy;

  /// 弹窗标题。不传则用「代理地址」。
  final String? title;

  /// 传入后弹窗顶部显示「连接方式」选择（跟随全局/直连/自动/手动代理），
  /// 且仅在选择「手动代理」时才显示地址输入与已存代理区。
  /// 不传则保持纯地址弹窗（全局代理入口）。
  final String? sourceProxyMode;

  /// 单模块连接方式切换回调。选择非手动模式时保存对应模式，选择手动代理时
  /// 仅切换 UI 展开地址区（真正写入地址仍由 onSave / onEditSaved 负责）。
  final Future<void> Function(String mode)? onModeChanged;

  @override
  State<ProxyDialog> createState() => _ProxyDialogState();
}

class _ProxyDialogState extends State<ProxyDialog> {
  late final _address = TextEditingController(text: widget.initial);
  String? _error;
  /// 打勾/ping 当前展示的地址：可能是「点选后的预览地址」，仅用于弹窗内展示。
  String _activeAddress = '';
  /// 真实生效地址：只有点「保存」才更新。未保存退出时用它把打勾/ping 复位，
  /// 保证「没保存直接退出会回退本来地址」。
  late String _committedAddress;
  /// 当前输入框绑定的是哪条已存地址（点选已存地址时设置；点「+添加代理」时清空）。
  /// 非空表示「编辑该条」，保存时走 onEditSaved 就地替换，而不是新增一条。
  String? _editingSaved;
  bool _saving = false;
  /// 单模块整合弹窗当前选择的连接方式；非单模块弹窗固定为 manual（地址区始终显示）。
  late String _mode;
  /// 地址输入框是否展开：全局与单模块手动代理共用同一套交互——打开默认收起，
  /// 只显示「已存代理」列表；点「添加代理」或点某条已存地址后才展开。
  bool _editorOpen = false;

  @override
  void initState() {
    super.initState();
    _mode = widget.sourceProxyMode ?? 'manual';
    // 打开代理地址弹窗：仅对当前正在使用的代理地址 ping 一次（不是输入框里的新值）。
    _activeAddress = widget.initial;
    _committedAddress = widget.initial;
    // 若当前地址本就是某条已存地址，打开即视为编辑该条：直接改输入框再保存
    // 应就地替换该条，而不是新增一条。点「+添加代理」会解除此绑定。
    if (widget.initial.isNotEmpty &&
        (widget.store != null ? widget.store!.savedProxies : widget.savedProxies)
            .contains(widget.initial)) {
      _editingSaved = widget.initial;
    }
    _pingAddress(_activeAddress);
  }

  /// 对指定地址测速一次：单模块代理写独立 ping 状态，全局代理写全局状态。
  /// 打开弹窗（真实地址）与点选已存地址（预览地址）都走这里，保证 ping 只落在打勾行。
  void _pingAddress(String address) {
    final store = widget.store;
    if (store == null || address.isEmpty) return;
    unawaited(widget.sourceProxy
        ? store.refreshSourceProxyPing(address)
        : store.refreshProxyPing(address));
  }

  /// 弹窗内的「已存代理」区块：+添加代理（清空输入框准备新增）+ 逐条已存地址。
  Widget _savedProxiesSection(BuildContext context) {
    final store = widget.store;
    // 用 store 作为监听源：删除后 _notify 会刷新列表（widget.savedProxies 只是快照）。
    if (store == null) return _savedProxyList(context, widget.savedProxies);
    return ListenableBuilder(
      listenable: store,
      builder: (context, _) => _savedProxyList(context, store.savedProxies),
    );
  }

  Widget _savedProxyList(BuildContext context, List<String> proxies) {
    final colors = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SizedBox(height: 12),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 4),
          child: Text(
            tr('已存代理'),
            style: TextStyle(color: colors.onSurfaceVariant, fontSize: 13),
          ),
        ),
        const SizedBox(height: 4),
        // +添加代理：展开输入框并清空，让用户直接输入新地址后点「保存」。
        ListTile(
          dense: true,
          contentPadding: const EdgeInsets.symmetric(horizontal: 4),
          leading: Icon(Icons.add, color: colors.primary),
          title:
              Text(tr('添加代理'), style: TextStyle(color: colors.primary)),
          onTap: () {
            _address.clear();
            _error = null;
            // 明确新增：解除与任何已存地址的绑定，保存时走 onSave 新增一条。
            _editingSaved = null;
            // 展开地址输入框（全局弹窗默认收起，点添加代理才出现）。
            setState(() => _editorOpen = true);
            _onChanged('');
          },
        ),
        for (final address in proxies) _savedProxyDialogRow(context, address),
      ],
    );
  }

  /// 已存代理列表中的一行：选中态、地址、当前地址的 ping 状态，以及详情/删除入口。
  Widget _savedProxyDialogRow(BuildContext context, String address) {
    final colors = Theme.of(context).colorScheme;
    // 打勾跟随「当前选中的地址」（预览态）：点选某条已存地址勾就跳到该行，
    // 但它只是预览+测速，真实生效地址直到点「保存」才写入 settings。
    // 没点保存直接退出弹窗时真实地址从未改动，下次打开按 widget.initial 复位，自然回退。
    final selected = _activeAddress.isNotEmpty && address == _activeAddress;
    final store = widget.store;
    String status = '';
    Color statusColor = colors.onSurfaceVariant;
    // ping 显示在打勾的那一行；点选已存地址会即时 ping 该地址，结果落在这行。
    if (selected && store != null) {
      final result = widget.sourceProxy
          ? store.sourceProxyPingResult
          : store.proxyPingResult;
      final checking = widget.sourceProxy
          ? store.sourceProxyPinging
          : store.proxyPinging;
      switch (result) {
        case null:
          status = checking ? tr('检测中…') : tr('尚未检测');
        case final r when r.ok:
          status = '${tr('已连接')}${r.latencyLabel.isNotEmpty ? ', Ping: ${r.latencyLabel}' : ''}';
          statusColor = colors.primary;
        case final r:
          status = '${tr('未连接')}${r.message.isNotEmpty ? ' · ${r.message}' : ''}';
          statusColor = colors.error;
      }
    }
    return ListTile(
      dense: true,
      contentPadding: const EdgeInsets.symmetric(horizontal: 4),
      leading: Icon(
        selected ? Icons.check : Icons.circle_outlined,
        color: selected ? colors.primary : colors.onSurfaceVariant,
      ),
      title: Text(address),
      subtitle: status.isEmpty
          ? null
          : Text(status, style: TextStyle(color: statusColor, fontSize: 12)),
      trailing: widget.onDeleteSaved == null
          ? null
          : IconButton(
              icon: Icon(Icons.info_outline, color: colors.primary, size: 20),
              tooltip: tr('代理详情'),
              onPressed: () => unawaited(widget.onDeleteSaved!(address)),
            ),
      onTap: () {
        // 点选即「预览」：打勾跳到该地址并 ping 一次测速，但不写入 settings——
        // 真实生效地址直到点「保存」才切换。没保存直接退出弹窗不会留下痕迹，
        // 下次打开按 widget.initial 复位，自然回退到本来地址。
        _address.text = address;
        _error = null;
        // 绑定这条已存地址：之后修改输入框再保存 = 就地编辑该条（位置不变），
        // 未改动直接保存也只是重新选中它，不会把它挪到列表顶部。
        _editingSaved = address;
        setState(() {
          _activeAddress = address; // 打勾即时跳到点选地址（仅预览）
          _editorOpen = true;
        });
        _pingAddress(address); // 点选即测速一次，结果落在打勾行
        _onChanged(address);
      },
    );
  }

  @override
  void dispose() {
    // 没点保存就退出：点选的预览地址从未写入 settings，把 ping 显示复位到真实生效地址，
    // 与「打勾/代理回退本来地址」保持一致，避免关闭后仍残留预览地址的测速结果。
    if (_activeAddress != _committedAddress) {
      _pingAddress(_committedAddress);
    }
    _address.dispose();
    super.dispose();
  }

  bool get _isValidInput => isValidProxyAddress(_address.text);

  void _onChanged(String value) {
    // 输入过程中实时刷新错误提示与保存按钮可用状态。
    if (mounted) setState(() {});
  }

  Future<void> _submit() async {
    final address = _address.text.trim();
    if (!isValidProxyAddress(address)) {
      setState(() => _error = tr('请输入合规的代理地址，如 http://127.0.0.1:7890'));
      return;
    }
    final onSave = widget.onSave;
    if (onSave == null) {
      // 未传回调（添加代理 / 单站源代理）：保持原行为，保存即关闭并返回地址。
      Navigator.pop(context, address);
      return;
    }
    // 代理地址弹窗：保存成功后留在弹窗，把状态行切换到新地址，直接显示 ping 速度。
    if (_saving) return;
    setState(() => _saving = true);
    final editing = _editingSaved;
    final onEditSaved = widget.onEditSaved;
    if (editing != null && onEditSaved != null) {
      // 只要绑定了已存地址就走「就地编辑」：old==new 时 replaceSavedProxy 是空操作，
      // 既不会新增条目，也不会把该地址挪到列表顶部（排序位置保持不变）；回调仍会
      // 切换当前代理并 ping 一次。只有真正新增（点「+添加代理」）才走 onSave 置顶。
      await onEditSaved(editing, address);
    } else {
      await onSave(address);
    }
    if (!mounted) return;
    setState(() {
      _activeAddress = address;
      // 只有保存成功才提交真实生效地址；未保存的预览退出后会复位到它。
      _committedAddress = address;
      // 编辑后输入框绑定的就是新地址；下次再改保存仍是编辑这条。
      if (editing != null) _editingSaved = address;
      _saving = false;
    });
  }

  /// 单模块整合弹窗顶部的「连接方式」选择。选手动代理只展开地址区（等保存地址），
  /// 选其余模式则即时保存并关闭弹窗（没有地址可填）。
  Future<void> _selectMode(String value) async {
    if (value == _mode) return;
    if (value == 'manual') {
      setState(() => _mode = value);
      return;
    }
    final onModeChanged = widget.onModeChanged;
    if (onModeChanged != null) await onModeChanged(value);
    if (!mounted) return;
    if (Navigator.canPop(context)) Navigator.pop(context);
  }

  Widget _modeSelector(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          tr('连接方式'),
          style: TextStyle(color: colors.onSurfaceVariant, fontSize: 13),
        ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          runSpacing: 4,
          children: [
            for (final entry in proxyModeLabels.entries)
              ChoiceChip(
                label: Text(entry.value),
                selected: _mode == entry.key,
                showCheckmark: false,
                visualDensity: VisualDensity.compact,
                onSelected: (_) => unawaited(_selectMode(entry.key)),
              ),
          ],
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    // 单模块整合弹窗：顶部显示连接方式；只有「手动代理」才显示地址编辑区。
    // 全局代理弹窗未传 sourceProxyMode，_mode 固定 manual，但地址输入框默认收起，
    // 只有点「添加代理」或点选已存地址（_editorOpen）后才展开，避免一进来就是旧地址。
    final integrated = widget.sourceProxyMode != null;
    final manual = _mode == 'manual';
    // 已存代理列表（含「添加代理」入口）：全局弹窗始终显示，作为用户操作的起点；
    // 单模块整合弹窗仅在「手动代理」模式显示。
    final showSaved = !integrated || manual;
    // 地址输入框：全局与单模块手动代理统一继承同一套交互——默认收起，只显示
    // 已存代理列表；点「添加代理」或点选某条已存地址后才展开，避免一进来就是旧地址。
    final showInput = manual && _editorOpen;
    // 键盘弹起（竖屏）或 iPad 横屏高度不足时，AlertDialog 的 content 若无高度约束，
    // 已存代理列表会把底部「取消/保存」挤到列表行上，出现文字重叠/按钮压行。
    // 给内容区一个可用高度上限并允许滚动：键盘一弹出内容自动收缩，按钮始终留在下方。
    final media = MediaQuery.of(context);
    final maxContentHeight = (media.size.height - media.viewInsets.bottom - 180)
        .clamp(150.0, 460.0)
        .toDouble();
    return AlertDialog(
      title: Text(widget.title ?? tr('代理地址')),
      content: SizedBox(
        width: 420,
        child: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: maxContentHeight),
          child: SingleChildScrollView(
            child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (integrated) ...[
              _modeSelector(context),
              if (showSaved) const SizedBox(height: 16),
            ],
            // 地址输入框：单模块手动模式始终展开；全局默认收起，点添加代理/点选已存地址后才展开。
            if (showInput) ...[
              FormTextField(
                controller: _address,
                autofocus: true,
                url: true,
                onChanged: _onChanged,
                onSubmitted: (_) {
                  if (_isValidInput) unawaited(_submit());
                },
                decoration: InputDecoration(
                  hintText: 'http://127.0.0.1:7890',
                  helperText: tr('格式：协议://地址:端口，例 http://127.0.0.1:7890、socks5://127.0.0.1:1080（支持 HTTP/HTTPS/SOCKS5）'),
                  errorText: _error,
                ),
              ),
              const SizedBox(height: 8),
            ],
            // 已存代理与「添加代理」：+添加代理展开输入框并清空准备新增，
            // 点选已存地址填入输入框并打勾（须点保存才生效）；详情按钮进入删除确认。
            // ping 只在选中的那一行内显示，不再于卡片下方重复一份。
            if (showSaved) _savedProxiesSection(context),
          ],
        ),
          ),
        ),
      ),
      actions: [
        FocusRing(
          radius: 20,
          child: TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(tr('取消')),
          ),
        ),
        if (showInput)
          FocusRing(
            radius: 20,
            child: FilledButton(
              // 地址不合规或保存中时按钮置灰，无法保存。
              onPressed: (_isValidInput && !_saving)
                  ? () => unawaited(_submit())
                  : null,
              child: Text(_saving ? tr('检测中…') : tr('保存')),
            ),
          ),
      ],
    );
  }
}
