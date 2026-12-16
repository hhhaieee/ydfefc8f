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
  String _activeAddress = '';
  /// 当前输入框绑定的是哪条已存地址（点选已存地址时设置；点「+添加代理」时清空）。
  /// 非空表示「编辑该条」，保存时走 onEditSaved 就地替换，而不是新增一条。
  String? _editingSaved;
  bool _saving = false;
  /// 单模块整合弹窗当前选择的连接方式；非单模块弹窗固定为 manual（地址区始终显示）。
  late String _mode;

  @override
  void initState() {
    super.initState();
    _mode = widget.sourceProxyMode ?? 'manual';
    // 打开代理地址弹窗：仅对当前正在使用的代理地址 ping 一次（不是输入框里的新值）。
    _activeAddress = widget.initial;
    // 若当前地址本就是某条已存地址，打开即视为编辑该条：直接改输入框再保存
    // 应就地替换该条，而不是新增一条。点「+添加代理」会解除此绑定。
    if (widget.initial.isNotEmpty &&
        (widget.store != null ? widget.store!.savedProxies : widget.savedProxies)
            .contains(widget.initial)) {
      _editingSaved = widget.initial;
    }
    final store = widget.store;
    if (store != null && _activeAddress.isNotEmpty) {
      // 单模块代理 ping 单模块地址并写入独立状态；全局代理写全局状态。
      unawaited(widget.sourceProxy
          ? store.refreshSourceProxyPing(_activeAddress)
          : store.refreshProxyPing(_activeAddress));
    }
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
        // +添加代理：清空输入框，让用户直接输入新地址后点「保存」。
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
    // 打勾跟随输入框当前地址：点选/输入后即刻打勾，不必等到保存。
    final selected = _address.text.trim() == address;
    final store = widget.store;
    String status = '';
    Color statusColor = colors.onSurfaceVariant;
    // ping 只在「打勾地址恰好是已保存并检测过的地址」时显示，避免给未保存的
    // 新地址挂上旧地址的检测结果，也不让未打勾的行留着一份 ping。
    if (selected && address == _activeAddress && store != null) {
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
        // 点选只填入输入框并即时打勾，不自动保存；全局与单模块弹窗统一为
        // 用户点「保存」才确定生效，避免「点一下就改了代理」的误操作。
        _address.text = address;
        _error = null;
        // 绑定这条已存地址：之后修改输入框再保存 = 编辑该条，而不是新增一条。
        _editingSaved = address;
        _onChanged(address);
      },
    );
  }

  @override
  void dispose() {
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
    // 选中已存地址后改写再保存：就地替换该条（old->new），而不是新增一条。
    // 新旧相同（点选即保存那次）时不触发替换，仅走正常保存。
    final onEditSaved = widget.onEditSaved;
    if (editing != null && editing != address && onEditSaved != null) {
      await onEditSaved(editing, address);
    } else {
      await onSave(address);
    }
    if (!mounted) return;
    setState(() {
      _activeAddress = address;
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
    // 全局代理弹窗未传 sourceProxyMode，_mode 固定 manual，地址区始终显示。
    final integrated = widget.sourceProxyMode != null;
    final showAddress = _mode == 'manual';
    return AlertDialog(
      title: Text(widget.title ?? tr('代理地址')),
      content: SizedBox(
        width: 420,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (integrated) ...[
              _modeSelector(context),
              if (showAddress) const SizedBox(height: 16),
            ],
            if (showAddress) ...[
              FormTextField(
                controller: _address,
                autofocus: !integrated,
                url: true,
                onChanged: _onChanged,
                onSubmitted: (_) {
                  if (_isValidInput) unawaited(_submit());
                },
                decoration: InputDecoration(
                  hintText: 'http://127.0.0.1:7890',
                  helperText: tr('支持 HTTP、HTTPS、SOCKS5'),
                  errorText: _error,
                ),
              ),
              // 已存代理与「添加代理」统一收进本弹窗：+添加代理清空输入框准备新增，
              // 点选已存地址即填入并打勾（须点保存才生效）；详情按钮进入删除确认。
              // ping 只在选中的那一行内显示，不再于卡片下方重复一份。
              _savedProxiesSection(context),
            ],
          ],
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
        if (showAddress)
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
