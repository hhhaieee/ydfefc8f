import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app_language.dart';
import '../../external_player.dart';
import '../../local_store.dart';
import '../../picture_in_picture.dart';
import '../../playback_session.dart';
import '../shell/app_shell.dart';
import '../widgets/form_text_field.dart';

/// 播放器选择子页面。
///
/// [session] 为空：设置页入口，选完只持久化默认播放器。
/// [session] 非空：播放页入口，选非内置项后立即用当前集地址跳转。
class ExternalPlayerPage extends StatefulWidget {
  const ExternalPlayerPage({
    super.key,
    required this.store,
    this.session,
    this.onFailure,
  });

  final LocalStore store;
  final PlaybackSession? session;
  final VoidCallback? onFailure;

  @override
  State<ExternalPlayerPage> createState() => _ExternalPlayerPageState();
}

class _ExternalPlayerPageState extends State<ExternalPlayerPage> {
  late String _selected;
  late EncodingMode _mode;
  late final TextEditingController _custom;
  // 是否从本页成功跳出去。跳转出去后抑制要保持到 App 回前台（由 app.dart 恢复），
  // 不能在本页 dispose 时提前恢复，否则进后台那一刻视频层回来又被自动画中画。
  bool _launched = false;

  @override
  void initState() {
    super.initState();
    _selected = widget.store.defaultPlayerKind;
    _mode = EncodingMode.fromRaw(widget.store.playerEncodingMode);
    _custom = TextEditingController(text: widget.store.customPlayerTemplate);
    // 播放页入口：打开选择页时就抑制自动画中画。此时内联视频正在播放，
    // 系统看到「正在渲染的视频层 + 后台音频」会在页面被覆盖/进后台时自动拉起
    // 画中画；抑制会让原生摘掉画中画专用 layer，物理上杜绝（不影响正常画面）。
    // 设置页入口（session==null）没有视频在播，无需抑制。
    if (widget.session != null) {
      unawaited(PictureInPicture.instance.setAutoEnterSuppressed(true));
    }
  }

  @override
  void dispose() {
    // 未跳转（用户只是浏览后返回/取消）→ 恢复自动画中画，避免抑制残留。
    // 已跳转 → 保持抑制，等 App 回前台由 app.dart 统一恢复。
    if (widget.session != null && !_launched) {
      unawaited(PictureInPicture.instance.setAutoEnterSuppressed(false));
    }
    _custom.dispose();
    super.dispose();
  }

  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message)),
    );
  }

  /// 请求头不匹配时的警告 + 替代方案。
  Future<void> _warnHeaders(PlayerSpec spec) async {
    final choice = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(tr('请求头不兼容')),
        content: Text(t3NeedsHeaders(spec.name)),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, 'lumenic'),
            child: const Text('Lumenic'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, 'fileball'),
            child: const Text('Fileball'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, 'builtin'),
            child: Text(tr('内置播放器')),
          ),
        ],
      ),
    );
    if (choice == null || !mounted) return;
    if (choice == 'builtin') {
      Navigator.pop(context);
      return;
    }
    await _selectAndLaunch(choice);
  }

  /// 选定并用当前线路跳转。
  Future<void> _selectAndLaunch(String id) async {
    final spec = specById(id);
    final session = widget.session;
    // 播放页入口（有 session）选的播放器仅本次临时生效，不写默认播放器；
    // 要长期生效得去「我的 → 播放 → 默认播放器」设置页（无 session）里选。
    if (session == null) {
      await widget.store.setDefaultPlayerKind(id);
    }
    if (mounted) setState(() => _selected = id);

    if (session == null || spec.builtin) {
      // 设置页入口 / 选内置：设置页入口已持久化；不跳转。
      if (spec.builtin && session != null) Navigator.pop(context);
      return;
    }

    // 自定义未填 → T2。
    if (spec.id == 'custom' &&
        (widget.store.customPlayerTemplate.trim().isEmpty)) {
      _toast(t2CustomEmpty);
      return;
    }

    PlayLine line;
    try {
      // 播放页入口：走独立桥会话（resolveExternal），不复用内置播放器正在
      // 用的那条。否则退后台 pause 内置会话后，外部播放器按同一桥地址取流
      // 会拿到 410/404。与「点播放直接分发」主链路一致。
      line = await session.externalPlayLine();
    } catch (_) {
      _toast(t5NoLine);
      widget.onFailure?.call();
      return;
    }
    if (line.url.trim().isEmpty) {
      _toast(t5NoLine);
      return;
    }

    // 需要请求头但播放器不支持 → 警告 + 替代（不静默跳转）。
    // 桥地址(127.0.0.1)的请求头由 Go 桥代发，外部播放器只需请求本机地址，
    // 与 handoffToExternalPlayer 主链路保持一致：桥地址不该触发 T3 误拦截。
    final isBridgeUrl = line.url.startsWith('http://127.0.0.1:') ||
        line.url.startsWith('https://127.0.0.1:');
    final needsHeaders = !isBridgeUrl && line.requiresHeaders;
    if (needsHeaders && !spec.supportsHeaders) {
      await _warnHeaders(spec);
      return;
    }

    final outcome = await launchExternal(
      spec: spec,
      lineUrl: line.url,
      encodingMode: _mode,
      customTemplate: widget.store.customPlayerTemplate,
    );
    switch (outcome) {
      case LaunchOutcome.notInstalled:
        _toast(t1NotInstalled(spec.name));
        break;
      case LaunchOutcome.invalidUrl:
        _toast(t4BuiltinCantPlay);
        break;
      case LaunchOutcome.emptyLine:
        _toast(t5NoLine);
        break;
      case LaunchOutcome.ok:
        // 跳出去了：抑制保持到 App 回前台（app.dart 恢复），本页 dispose 不恢复。
        _launched = true;
        // 保活 Go 流服务：本页入口和「点播放直接分发」主链路一样，跳转成功后
        // 必须启动静音保活，否则 App 退后台后 goroutine 被 iOS 挂起，外部播放器
        // 只能拿到几 Kb/s 的残缺流甚至播不了。回前台由 app.dart 统一 stop。
        unawaited(ExternalPlaybackKeepAlive.start());
        break;
    }
  }

  /// 在网页中打开：取当前线路地址，用系统浏览器打开。
  Future<void> _openInBrowser() async {
    final session = widget.session;
    if (session == null) return;
    try {
      final line = await session.currentPlayLine();
      if (line.url.trim().isEmpty) {
        _toast(t5NoLine);
        return;
      }
      final ok = await launchInBrowser(line.url);
      if (ok) {
        _launched = true;
        // 浏览器打开桥地址同样需要保活 Go 流服务，避免退后台被挂起后龟速/播不了。
        unawaited(ExternalPlaybackKeepAlive.start());
      } else {
        _toast(tr('没有可用的浏览器'));
      }
    } catch (_) {
      _toast(t5NoLine);
    }
  }

  /// 复制播放链接：完整地址（带签名参数）。
  Future<void> _copyLink() async {
    final session = widget.session;
    if (session == null) return;
    try {
      final line = await session.currentPlayLine();
      if (line.url.trim().isEmpty) {
        _toast(t5NoLine);
        return;
      }
      await Clipboard.setData(ClipboardData(text: line.url));
      _toast(t6Copied);
    } catch (_) {
      _toast(t5NoLine);
    }
  }

  Future<void> _editCustom() async {
    final value = await showDialog<String>(
      context: context,
      builder: (context) {
        final controller = TextEditingController(text: _custom.text);
        return AlertDialog(
          title: Text(tr('自定义播放器')),
          content: SizedBox(
            width: 420,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                FormTextField(
                  controller: controller,
                  autofocus: true,
                  onSubmitted: (text) => Navigator.pop(context, text.trim()),
                  decoration: InputDecoration(
                    hintText: 'myplayer://play?url={url}',
                  ),
                ),
                const SizedBox(height: 12),
                Text(
                  tr('{url} 换成编码后的地址，{raw} 换成原样地址。'),
                  style: TextStyle(
                    fontSize: 12,
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: Text(tr('取消')),
            ),
            TextButton(
              onPressed: () => Navigator.pop(context, controller.text.trim()),
              child: Text(tr('保存')),
            ),
          ],
        );
      },
    );
    if (value == null) return;
    // 格式检查：能解析且 scheme 非空；不合法只提示，不清空输入（9.2）。
    final uri = Uri.tryParse(value);
    if (value.isNotEmpty &&
        (!value.contains('{url}') && !value.contains('{raw}') && !value.contains('{rawNoScheme}') ||
            uri == null ||
            uri.scheme.isEmpty)) {
      _toast(tr('模板要包含 {url} 或 {raw}，且 scheme 不能为空'));
      return;
    }
    _custom.text = value;
    await widget.store.setCustomPlayerTemplate(value);
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final label = TextStyle(fontSize: 12, color: colors.onSurfaceVariant);
    return Scaffold(
      appBar: AppBar(
        title: Text(tr('播放器')),
        leading: IconButton(
          icon: const Icon(Icons.arrow_back),
          tooltip: tr('返回'),
          onPressed: () => Navigator.pop(context),
        ),
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
        children: [
          Padding(
            padding: const EdgeInsets.only(left: 4, bottom: 8),
            child: Text(tr('默认播放器'), style: label),
          ),
          Card(
            margin: EdgeInsets.zero,
            child: Column(
              children: [
                for (final (index, spec) in kPlayers.indexed) ...[
                  if (index > 0) const Divider(indent: 16, endIndent: 16),
                  ListTile(
                    title: Row(
                      children: [
                        Text(spec.name),
                        if (spec.needsVerification)
                          Padding(
                            padding: const EdgeInsets.only(left: 6),
                            child: Icon(Icons.science_outlined,
                                size: 14, color: colors.tertiary),
                          ),
                      ],
                    ),
                    subtitle: spec.id == 'custom'
                        ? Text(widget.store.customPlayerTemplate,
                            style: label)
                        : spec.needsVerification
                            ? Text(tr('scheme 待真机实测'), style: label)
                            : null,
                    trailing: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (spec.id == 'custom')
                          IconButton(
                            icon: const Icon(Icons.edit_outlined),
                            tooltip: tr('编辑自定义模板'),
                            onPressed: _editCustom,
                          ),
                        if (_selected == spec.id)
                          Icon(Icons.check_rounded, color: colors.primary),
                      ],
                    ),
                    selected: _selected == spec.id,
                    onTap: () => _selectAndLaunch(spec.id),
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(height: 16),
          Padding(
            padding: const EdgeInsets.only(left: 4),
            child: Text(tr('编码模式'), style: label),
          ),
          Card(
            margin: EdgeInsets.zero,
            child: Column(
              children: [
                for (final (index, mode) in EncodingMode.values.indexed) ...[
                  if (index > 0) const Divider(indent: 16, endIndent: 16),
                  ListTile(
                    title: Text(switch (mode) {
                      EncodingMode.auto => tr('自动'),
                      EncodingMode.encode => tr('强制编码'),
                      EncodingMode.raw => tr('不编码'),
                    }),
                    trailing: _mode == mode
                        ? Icon(Icons.check_rounded, color: colors.primary)
                        : null,
                    onTap: () async {
                      await widget.store.setPlayerEncodingMode(mode.rawValue);
                      if (mounted) setState(() => _mode = mode);
                    },
                  ),
                ],
              ],
            ),
          ),
          if (widget.session != null) ...[
            const SizedBox(height: 20),
            Text(tr('快捷动作'), style: label),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                OutlinedButton.icon(
                  icon: const Icon(Icons.open_in_new_rounded, size: 18),
                  label: Text(tr('用外部播放器播放')),
                  onPressed: () {
                    if (specById(_selected).builtin) {
                      _toast(tr('请先选一个外部播放器'));
                      return;
                    }
                    unawaited(_selectAndLaunch(_selected));
                  },
                ),
                OutlinedButton.icon(
                  icon: const Icon(Icons.public_rounded, size: 18),
                  label: Text(tr('在网页中打开')),
                  onPressed: _openInBrowser,
                ),
                OutlinedButton.icon(
                  icon: const Icon(Icons.copy_rounded, size: 18),
                  label: Text(tr('复制播放链接')),
                  onPressed: _copyLink,
                ),
                OutlinedButton.icon(
                  icon: const Icon(Icons.play_arrow_rounded, size: 18),
                  label: Text(tr('用内置播放器')),
                  onPressed: () {
                    Navigator.pop(context);
                    _toast(tr('已切回内置播放器'));
                  },
                ),
              ],
            ),
          ],
          if (widget.session != null) ...[
            const SizedBox(height: 12),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 4),
              child: Text(
                tr('这里选的播放器只对本次播放生效。想长期使用，请到「我的 → 播放 → 默认播放器」里设置。'),
                style: label.copyWith(color: colors.primary),
              ),
            ),
          ],
          const SizedBox(height: 20),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4),
            child: Text(
              tr('选内置以外的：点「播放」就交给那个 App，没装会提示。\n'
                  '要选能播 HLS（m3u8）的播放器。\n\n'
                  '「自动」按各播放器的习惯来。\n'
                  '某个播放器打不开时，试试强制编码或不编码。\n\n'
                  '自定义播放器填播放器的 URL Scheme：\n'
                  '{url} 换成编码后的地址，{raw} 换成原样地址。\n'
                  '填好后在上面选「自定义」。'),
              style: label,
            ),
          ),
        ],
      ),
    );
  }
}

/// 从任意入口打开播放器选择页。
Future<void> openExternalPlayerPicker(
  BuildContext context, {
  required LocalStore store,
  PlaybackSession? session,
  VoidCallback? onFailure,
}) =>
    openPage<void>(
      context,
      (_) => ExternalPlayerPage(
        store: store,
        session: session,
        onFailure: onFailure,
      ),
    );
