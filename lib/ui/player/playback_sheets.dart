import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';

import '../../app_language.dart';
import '../../external_player.dart';
import '../../media_controls.dart';
import '../../models.dart';
import '../../playback_preferences.dart';
import '../../playback_session.dart';
import '../app_scope.dart';
import '../detail/source_switch_page.dart';
import '../shell/app_shell.dart';
import '../theme/app_theme.dart';
import 'cast_page.dart';
import 'danmaku_settings.dart';
import 'external_player_page.dart';

(Color, ThemeData)? _darkPlayerTheme;

ThemeData playerTheme(BuildContext context) {
  final theme = Theme.of(context);
  if (theme.brightness == Brightness.dark) return theme;
  final seed = theme.colorScheme.primary;
  if (_darkPlayerTheme case (final cached, final dark) when cached == seed) {
    return dark;
  }
  final dark = AppTheme.build(seed, Brightness.dark, television: false);
  _darkPlayerTheme = (seed, dark);
  return dark;
}

Future<void> showPlayerSheet(
  BuildContext context,
  WidgetBuilder builder, {
  bool dark = true,
  bool fitContent = false,
  Color? barrierColor,
}) {
  final theme = dark ? playerTheme(context) : Theme.of(context);
  final height = MediaQuery.sizeOf(context).height * .6;
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    barrierColor: barrierColor,
    backgroundColor: theme.colorScheme.surfaceContainerLow,
    constraints: fitContent
        ? BoxConstraints(maxHeight: height)
        : BoxConstraints.tightFor(height: height),
    builder: (context) => Theme(
      data: theme,
      child: DefaultTextStyle.merge(
        style: TextStyle(color: theme.colorScheme.onSurface),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Center(
              child: Container(
                width: 32,
                height: 4,
                margin: const EdgeInsets.only(top: 10),
                decoration: BoxDecoration(
                  color: theme.colorScheme.onSurfaceVariant,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ),
            Flexible(child: Builder(builder: builder)),
          ],
        ),
      ),
    ),
  );
}

class SheetHeader extends StatelessWidget {
  const SheetHeader({super.key, required this.children});
  final List<Widget> children;

  @override
  Widget build(BuildContext context) => SizedBox(
    height: 48,
    child: Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 8, 0),
      child: Row(spacing: 8, children: children),
    ),
  );
}

const sheetTitle = TextStyle(fontSize: 20, fontWeight: FontWeight.w700);

class PlaybackSettings extends StatelessWidget {
  const PlaybackSettings({
    super.key,
    required this.session,
    required this.onFailure,
    this.onMiniWindow,
  });
  final PlaybackSession session;
  final VoidCallback onFailure;
  final VoidCallback? onMiniWindow;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      SheetHeader(
        children: [
          Expanded(child: Text(tr('播放设置'), style: sheetTitle)),
          IconButton(
            onPressed: () => Navigator.pop(context),
            icon: const Icon(Icons.close_rounded),
            tooltip: tr('关闭'),
          ),
        ],
      ),
      Expanded(
        child: PlaybackSettingsList(
          session: session,
          onFailure: onFailure,
          onMiniWindow: onMiniWindow,
          onCast: () {
            final navigator = Navigator.of(context);
            navigator.pop();
            unawaited(startCast(navigator.context, session));
          },
        ),
      ),
    ],
  );
}

class PlaybackSettingsList extends StatelessWidget {
  const PlaybackSettingsList({
    super.key,
    required this.session,
    required this.onFailure,
    this.onMiniWindow,
    required this.onCast,
  });
  final PlaybackSession session;
  final VoidCallback onFailure;
  final VoidCallback? onMiniWindow;
  final VoidCallback onCast;

  Future<void> _change(Future<void> Function() change) async {
    try {
      await change();
    } catch (_) {
      onFailure();
    }
  }

  /// 是否存在可用于换源的其它同类模块（已启用、非当前模块、成人属性一致）。
  bool _canSwitchSource() {
    final source = session.detail.drama.source;
    final adult = SourceSite.isAdult(source);
    return session.store.sources.any(
      (site) => site.id != source && site.adult == adult,
    );
  }

  void _switchSource(BuildContext context) {
    // 先让当前会话停播并释放，避免新片 push 上来后旧片仍在后台出声（双播放）。
    session.stopForSourceSwitch();
    final navigator = Navigator.of(context);
    navigator.pop();
    unawaited(
      openPage<void>(
        navigator.context,
        (_) => SourceSwitchPage(
          store: session.store,
          drama: session.detail.drama,
        ),
      ),
    );
  }

  /// 推荐刷剧换模块源：停播当前会话后关闭设置面板，通知 RecommendPage 弹选源面板。
  void _switchRecommendSource(BuildContext context) {
    session.stopForSourceSwitch();
    Navigator.of(context).pop();
    recommendSwitchSource.value++;
  }

  /// 一行内的等宽动作卡片：竖排「图标 + 标题（+ 可选副标题）」，整块可点，
  /// 用 Expanded 让多个入口平分并占满整行。用于 播放器 / 换源 / 推荐源。
  Widget _gridAction({
    required BuildContext context,
    required IconData icon,
    required String label,
    String? subtitle,
    required VoidCallback onTap,
  }) {
    final colors = Theme.of(context).colorScheme;
    return Expanded(
      child: Material(
        color: colors.surfaceContainerHighest.withValues(alpha: 0.45),
        borderRadius: BorderRadius.circular(14),
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(14),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 16, horizontal: 6),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(icon, size: 24, color: colors.primary),
                const SizedBox(height: 8),
                Text(
                  label,
                  style: TextStyle(fontSize: 14, color: colors.onSurface),
                  textAlign: TextAlign.center,
                ),
                if (subtitle != null && subtitle.isNotEmpty) ...[
                  const SizedBox(height: 4),
                  Text(
                    subtitle,
                    style: TextStyle(
                      fontSize: 11,
                      color: colors.onSurfaceVariant,
                    ),
                    textAlign: TextAlign.center,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: session,
    builder: (context, _) {
      final colors = Theme.of(context).colorScheme;
      final label = TextStyle(fontSize: 14, color: colors.onSurfaceVariant);
      return ListView(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
        children: [
          Text(tr('倍速'), style: label),
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final speed in playbackSpeeds)
                _Choice(
                  label: '${speed}x',
                  selected: speed == session.speed,
                  onSelected: () => _change(() => session.setSpeed(speed)),
                ),
            ],
          ),
          if (Platform.isIOS && !session.audio) ...[
            const SizedBox(height: 8),
            // 播放器 / 换源 / 推荐 三个入口同一行、等宽占满整行。
            // 必须包 IntrinsicHeight：Row 在 ListView（垂直高度无界）里用
            // stretch 交叉轴会给子项传入无穷高，导致 BoxConstraints 断言失败、
            // 整段设置面板从此处起不再渲染（只剩倍速且能一直空滑）。
            IntrinsicHeight(
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  _gridAction(
                    context: context,
                    icon: Icons.open_in_new_rounded,
                    label: tr('播放器'),
                    subtitle: specById(session.store.defaultPlayerKind).name,
                    onTap: () {
                      Navigator.pop(context);
                      unawaited(openExternalPlayerPicker(
                        context,
                        store: session.store,
                        session: session,
                        onFailure: onFailure,
                      ));
                    },
                  ),
                  if (_canSwitchSource())
                    _gridAction(
                      context: context,
                      icon: Icons.travel_explore_rounded,
                      label: tr('换源'),
                      onTap: () => _switchSource(context),
                    ),
                  if (session.feedMode)
                    _gridAction(
                      context: context,
                      icon: Icons.switch_video_rounded,
                      label: tr('推荐源'),
                      onTap: () => _switchRecommendSource(context),
                    ),
                ],
              ),
            ),
          ],
          const SizedBox(height: 18),
          Text(tr('清晰度'), style: label),
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: session.local
                ? [
                    _Choice(
                      label: session.qualityLabel,
                      selected: true,
                      onSelected: null,
                    ),
                  ]
                : [
                    for (final quality in [...session.qualities, 0])
                      _Choice(
                        label: quality == 0
                            ? (session.quality == 0
                                  ? session.qualityLabel
                                  : tr('自动'))
                            : '${quality}P',
                        selected: quality == session.quality,
                        onSelected: session.ready
                            ? () => _change(() => session.setQuality(quality))
                            : null,
                      ),
                  ],
          ),
          if (!session.audio) ...[
            const SizedBox(height: 18),
            Text(tr('画面比例'), style: label),
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final fit in VideoFit.values)
                  _Choice(
                    label: fit.label,
                    selected: fit == session.videoFit,
                    onSelected: () => _change(() => session.setVideoFit(fit)),
                  ),
              ],
            ),
          ],
          const SizedBox(height: 18),
          Text(sleepTimerLabel(session), style: label),
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final choice in sleepChoices)
                _Choice(
                  label: choice.label,
                  selected: choice.selected(session),
                  onSelected: () => choice.apply(session),
                ),
            ],
          ),
          if (session.danmakuSupported) ...[
            const SizedBox(height: 8),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(tr('弹幕')),
              value: session.danmakuEnabled,
              onChanged: (_) => _change(session.toggleDanmaku),
            ),
            ExpansionTile(
              tilePadding: EdgeInsets.zero,
              childrenPadding: const EdgeInsets.only(bottom: 8),
              shape: const Border(),
              collapsedShape: const Border(),
              leading: const Icon(Icons.text_fields_rounded),
              title: Text(tr('弹幕样式')),
              subtitle: Text(
                tr('字号、颜色、透明度、合并与显示区域'),
                style: TextStyle(fontSize: 12, color: label.color),
              ),
              children: [
                DanmakuSettings(
                  session: session,
                  onFailure: onFailure,
                  dense: true,
                ),
              ],
            ),
          ],
          if (MediaControls.supported) ...[
            if (!session.danmakuSupported) const SizedBox(height: 8),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(tr('后台播放')),
              subtitle: Text(
                Platform.isAndroid || Platform.isIOS
                    ? tr('离开应用或锁屏后继续播放')
                    : tr('最小化后继续播放'),
                style: TextStyle(fontSize: 12, color: label.color),
              ),
              value: session.backgroundPlayback,
              onChanged: (value) => _change(
                () => session.setLeaveBehavior(
                  background: value,
                  pip: false,
                ),
              ),
            ),
            if (Platform.isAndroid || Platform.isIOS)
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(tr('自动画中画')),
                subtitle: Text(
                  tr('播放中回到桌面时自动进入画中画（横竖屏均可）'),
                  style: TextStyle(fontSize: 12, color: label.color),
                ),
                value: session.preferences.autoPictureInPicture,
                onChanged: (value) => _change(
                  () => session.setLeaveBehavior(
                    background: false,
                    pip: value,
                  ),
                ),
              ),
          ],
          if (session.preferences.actionButton == PlayerActionButton.pip)
            if (onMiniWindow case final onMiniWindow?)
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.picture_in_picture_alt_rounded),
                title: Text(tr('小窗播放')),
                onTap: onMiniWindow,
              ),
          if (session.preferences.actionButton == PlayerActionButton.cast &&
              castSupported)
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: const Icon(Icons.cast_rounded),
              title: Text(tr('投屏')),
              onTap: onCast,
            ),
        ],
      );
    },
  );
}

typedef SleepChoice = ({
  String label,
  bool Function(PlaybackSession) selected,
  void Function(PlaybackSession) apply,
});

final List<SleepChoice> sleepChoices = [
  (
    label: tr('关闭'),
    selected: (session) =>
        session.sleepMinutes == 0 && !session.sleepAtEpisodeEnd,
    apply: (session) => session.setSleepTimer(),
  ),
  (
    label: tr('播完本集'),
    selected: (session) => session.sleepAtEpisodeEnd,
    apply: (session) => session.setSleepTimer(episodeEnd: true),
  ),
  for (final minutes in const [15, 30, 60, 90])
    (
      label: tr('{0} 分钟', [minutes]),
      selected: (session) => session.sleepMinutes == minutes,
      apply: (session) => session.setSleepTimer(minutes: minutes),
    ),
];

String sleepTimerLabel(PlaybackSession session) {
  if (session.sleepAtEpisodeEnd) return tr('定时停止 · 本集播完后暂停');
  final at = session.sleepAt;
  if (at == null) return tr('定时停止');
  final time =
      '${at.hour.toString().padLeft(2, '0')}:${at.minute.toString().padLeft(2, '0')}';
  return tr('定时停止 · {0} 暂停', [time]);
}

class _Choice extends StatelessWidget {
  const _Choice({
    required this.label,
    required this.selected,
    required this.onSelected,
  });
  final String label;
  final bool selected;
  final VoidCallback? onSelected;

  @override
  Widget build(BuildContext context) => ChoiceChip(
    label: Text(label),
    selected: selected,
    showCheckmark: false,
    shape: const StadiumBorder(),
    onSelected: onSelected == null ? null : (_) => onSelected!(),
  );
}
