import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../widgets/focus_ring.dart';

/// 模块卡片里的一行信息：始终只占一行，内容过长时用「更多」展开全文，
/// 让所有卡片保持统一、紧凑的高度。已安装卡片与批量安装结果面板共用。
class CompactLine extends StatelessWidget {
  const CompactLine(this.text, {this.color, super.key});

  final String text;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final style = DefaultTextStyle.of(context).style.copyWith(color: color);
    return LayoutBuilder(
      builder: (context, constraints) {
        final painter = TextPainter(
          text: TextSpan(text: text, style: style),
          maxLines: 1,
          textDirection: Directionality.of(context),
          textScaler: MediaQuery.textScalerOf(context),
        )..layout(maxWidth: (constraints.maxWidth - 44).clamp(0.0, double.infinity));
        final expandable = painter.didExceedMaxLines || text.contains('\n');
        painter.dispose();

        final label = Text(
          text.replaceAll('\n', ' '),
          style: style,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        );
        if (!expandable) return label;

        return FocusRing(
          radius: 8,
          scale: 1,
          child: InkWell(
            focusColor: Colors.transparent,
            borderRadius: BorderRadius.circular(8),
            onTap: () => showDialog<void>(
              context: context,
              builder: (_) => FullTextDialog(text),
            ),
            child: Row(
              children: [
                Expanded(child: label),
                const SizedBox(width: 4),
                Text(
                  '更多',
                  style: style.copyWith(
                    color: theme.colorScheme.primary,
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

/// 模块标题：限制级模块带红色「限制级」提醒徽标。
class ModuleTitle extends StatelessWidget {
  const ModuleTitle(this.text, {required this.adult, super.key});
  final String text;
  final bool adult;

  @override
  Widget build(BuildContext context) {
    if (!adult) return Text(text);
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return Row(
      spacing: 8,
      children: [
        Flexible(child: Text(text)),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
          decoration: BoxDecoration(
            color: colors.errorContainer,
            borderRadius: BorderRadius.circular(6),
          ),
          child: Text(
            '限制级',
            style: theme.textTheme.labelSmall?.copyWith(
              color: colors.onErrorContainer,
              fontWeight: FontWeight.w600,
            ),
          ),
        ),
      ],
    );
  }
}

/// 展示被「更多」截断的完整信息，tv 遥控上下键可滚动。
class FullTextDialog extends StatefulWidget {
  const FullTextDialog(this.text, {super.key});
  final String text;

  @override
  State<FullTextDialog> createState() => _FullTextDialogState();
}

class _FullTextDialogState extends State<FullTextDialog> {
  final _scroll = ScrollController();

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  KeyEventResult _onKey(KeyEvent event) {
    final step = switch (event.logicalKey) {
      LogicalKeyboardKey.arrowUp => -120.0,
      LogicalKeyboardKey.arrowDown => 120.0,
      _ => null,
    };
    if (event is KeyUpEvent || step == null || !_scroll.hasClients) {
      return KeyEventResult.ignored;
    }
    final position = _scroll.position;
    _scroll.animateTo(
      (position.pixels + step).clamp(0, position.maxScrollExtent),
      duration: const Duration(milliseconds: 150),
      curve: Curves.easeOut,
    );
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    content: ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 600),
      child: SizedBox(
        width: double.maxFinite,
        child: Focus(
          autofocus: true,
          onKeyEvent: (_, event) => _onKey(event),
          child: SingleChildScrollView(
            controller: _scroll,
            child: Text(widget.text),
          ),
        ),
      ),
    ),
  );
}
