import 'package:flutter/material.dart';

import '../../app_language.dart';
import '../../core_bridge.dart';
import '../../models.dart';
import '../../theme_color.dart';
import '../app_scope.dart';
import 'bar_button.dart';
import 'focus_ring.dart';
import 'page_header.dart';
import 'search_field.dart';

class SourceBar extends StatelessWidget {
  const SourceBar({
    super.key,
    required this.source,
    required this.onSwitchSource,
    required this.onOpenSearch,
    required this.onSearchSubmitted,
    this.searchController,
    this.recentSearches = const [],
    this.onForgetSearch,
    this.televisionLeading,
    this.leading = const [],
    this.actions = const [],
    this.sources = const [],
    this.currentSourceId = '',
    this.onSelectSource,
    this.onMoreSources,
    this.spin,
  });
  final List<Widget> leading;
  final String source;
  final void Function(BuildContext anchor) onSwitchSource;
  final VoidCallback onOpenSearch;
  final ValueChanged<String> onSearchSubmitted;
  final TextEditingController? searchController;
  final List<String> recentSearches;
  final ValueChanged<String>? onForgetSearch;
  final Widget? televisionLeading;
  final List<Widget> actions;

  /// 首页源快捷切换：全部标签横向滑动，可左右滑出更多。
  final List<SourceSite> sources;
  final String currentSourceId;
  final void Function(String id)? onSelectSource;
  final VoidCallback? onMoreSources;

  /// 分类栏横滑时驱动「更多站源」球体同步旋转。
  final ValueNotifier<double>? spin;

  static final _idleSpin = ValueNotifier<double>(0);

  @override
  Widget build(BuildContext context) {
    final form = AppScope.formFactorOf(context);
    final hint = tr('在 {0} 中搜索', [source]);
    final switcher = Builder(
      builder: (anchor) => _BallButton(
        tooltip: tr('切换站源'),
        onPressed: () => onSwitchSource(anchor),
      ),
    );
    final search = BarButton(
      icon: Icons.search_rounded,
      tooltip: hint,
      onPressed: onOpenSearch,
    );
    return switch (form) {
      // 手机与平板一致：首页顶部用「全部站源标签横滑」的多模块条，
      // 可左右滑出更多、切换站源后自动滚到选中项；不再只显示单一模块名。
      // ——仅把 pad 从原来的 PageHeader(单一模块)改为横滑条；window 桌面端
      // 保留原有 PageHeader + 内嵌搜索框，phone 分支本身未改。
      FormFactor.phone || FormFactor.pad => _phoneHomeHeader(context, switcher),
      FormFactor.window => PageHeader(
        title: source,
        actions: [
          ...leading,
          switcher,
          const SizedBox(width: 4),
          _RecentSearchField(
            width: MediaQuery.sizeOf(context).width >= 900 ? 320 : 240,
            hint: hint,
            controller: searchController,
            recent: recentSearches,
            onSubmitted: onSearchSubmitted,
            onForget: onForgetSearch,
          ),
          const SizedBox(width: 4),
          ...actions,
        ],
      ),
      FormFactor.television => SizedBox(
        height: 48,
        child: Row(
          spacing: 10,
          children: [
            ?televisionLeading,
            const Spacer(),
            Text(
              source,
              style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
            ),
            switcher,
            search,
            ...actions,
          ],
        ),
      ),
    };
  }

  /// 手机首页：全部源标签横向滑动，可左右滑出更多；切换源后自动滚到选中项。
  /// 末尾保留圆形「更多」入口打开完整站源面板。搜索入口在右下角悬浮按钮。
  Widget _phoneHomeHeader(BuildContext context, Widget switcher) {
    final colors = Theme.of(context).colorScheme;
    final hasChips = sources.isNotEmpty && onSelectSource != null;
    if (!hasChips) {
      return Container(
        color: colors.surface,
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
        child: Row(children: [...leading, ...actions]),
      );
    }
    return Container(
      color: colors.surface,
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 6),
      child: SizedBox(
        height: 34,
        child: Row(
          children: [
            Expanded(
              child: Stack(
                children: [
                  _SourceChips(
                    sources: sources,
                    currentSourceId: currentSourceId,
                    onSelectSource: onSelectSource!,
                    spin: spin,
                  ),
                  Positioned(
                    right: 0,
                    top: 0,
                    bottom: 0,
                    width: 10,
                    child: IgnorePointer(
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          gradient: LinearGradient(
                            colors: [
                              colors.surface.withValues(alpha: 0),
                              colors.surface.withValues(alpha: 0),
                              colors.surface,
                            ],
                            stops: const [0, 0.55, 1],
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
            ValueListenableBuilder<double>(
              valueListenable: spin ?? _idleSpin,
              builder: (context, value, _) => Transform.rotate(
                angle: value / 40,
                child: SizedBox(
                  width: 34,
                  height: 34,
                  child: Tooltip(
                    message: tr('更多站源'),
                    child: ClipOval(
                      child: Material(
                        color: Colors.transparent,
                        child: InkWell(
                          onTap: onMoreSources ?? () => onSwitchSource(context),
                          child: Image.asset(
                            _ballAsset(context),
                            width: 34,
                            height: 34,
                            fit: BoxFit.cover,
                            filterQuality: FilterQuality.high,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
            ...leading,
            ...actions,
          ],
        ),
      ),
    );
  }
}

/// 首页源标签：全部横向滑动，末尾附「更多」入口；切换源后把选中项滚到可见。
class _SourceChips extends StatefulWidget {
  const _SourceChips({
    required this.sources,
    required this.currentSourceId,
    required this.onSelectSource,
    this.spin,
  });
  final List<SourceSite> sources;
  final String currentSourceId;
  final ValueChanged<String> onSelectSource;
  final ValueNotifier<double>? spin;

  @override
  State<_SourceChips> createState() => _SourceChipsState();
}

class _SourceChipsState extends State<_SourceChips> {
  final _controller = ScrollController();
  final _keys = <String, GlobalKey>{};

  GlobalKey _keyFor(String id) => _keys.putIfAbsent(id, () => GlobalKey());

  @override
  void initState() {
    super.initState();
    _controller.addListener(_spun);
    WidgetsBinding.instance.addPostFrameCallback((_) => _ensureVisible());
  }

  void _spun() => widget.spin?.value = _controller.offset;

  @override
  void didUpdateWidget(covariant _SourceChips oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.currentSourceId != widget.currentSourceId) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _ensureVisible());
    }
  }

  void _ensureVisible() {
    if (!mounted) return;
    final target = _keyFor(widget.currentSourceId).currentContext;
    if (target != null) {
      Scrollable.ensureVisible(
        target,
        alignment: 0.5,
        duration: const Duration(milliseconds: 250),
        curve: Curves.easeOut,
      );
    }
  }

  @override
  void dispose() {
    _controller.removeListener(_spun);
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return ListView.separated(
      controller: _controller,
      scrollDirection: Axis.horizontal,
      padding: const EdgeInsets.symmetric(horizontal: 2),
      itemCount: widget.sources.length,
      separatorBuilder: (_, _) => const SizedBox(width: 8),
      itemBuilder: (context, index) {
        final site = widget.sources[index];
        final selected = site.id == widget.currentSourceId;
        return Container(
          key: _keyFor(site.id),
          child: ChoiceChip(
            label: Text(
              site.name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
            selected: selected,
            showCheckmark: false,
            visualDensity: VisualDensity.compact,
            padding: const EdgeInsets.symmetric(horizontal: 6),
            onSelected: (_) => widget.onSelectSource(site.id),
          ),
        );
      },
    );
  }
}

class _RecentSearchField extends StatefulWidget {
  const _RecentSearchField({
    required this.width,
    required this.hint,
    required this.controller,
    required this.recent,
    required this.onSubmitted,
    required this.onForget,
  });
  final double width;
  final String hint;
  final TextEditingController? controller;
  final List<String> recent;
  final ValueChanged<String> onSubmitted;
  final ValueChanged<String>? onForget;

  @override
  State<_RecentSearchField> createState() => _RecentSearchFieldState();
}

class _RecentSearchFieldState extends State<_RecentSearchField> {
  final _ownController = TextEditingController();
  final _focus = FocusNode();
  final _overlay = OverlayPortalController()..show();
  final _link = LayerLink();
  var _active = false;

  TextEditingController get _controller => widget.controller ?? _ownController;

  @override
  void dispose() {
    _ownController.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _pick(String query) {
    _focus.unfocus();
    widget.onSubmitted(query);
  }

  Widget _options(BuildContext context) => ListenableBuilder(
    listenable: _controller,
    builder: (context, _) {
      if (!_active || _controller.text.isNotEmpty || widget.recent.isEmpty) {
        return const SizedBox.shrink();
      }
      return CompositedTransformFollower(
        link: _link,
        showWhenUnlinked: false,
        targetAnchor: Alignment.bottomLeft,
        offset: const Offset(0, 4),
        child: Align(
          alignment: Alignment.topLeft,
          child: TextFieldTapRegion(
            child: SizedBox(
              width: widget.width,
              child: Material(
                elevation: 3,
                borderRadius: BorderRadius.circular(12),
                clipBehavior: Clip.antiAlias,
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 360),
                  child: ListView(
                    shrinkWrap: true,
                    padding: const EdgeInsets.symmetric(vertical: 6),
                    children: [
                      for (final query in widget.recent)
                        GestureDetector(
                          onSecondaryTap: () => widget.onForget?.call(query),
                          child: ListTile(
                            dense: true,
                            leading: const Icon(
                              Icons.history_rounded,
                              size: 18,
                            ),
                            title: Text(
                              query,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                            onTap: () => _pick(query),
                            onLongPress: () => widget.onForget?.call(query),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    },
  );

  @override
  Widget build(BuildContext context) => Focus(
    canRequestFocus: false,
    skipTraversal: true,
    onFocusChange: (value) => setState(() => _active = value),
    child: CompositedTransformTarget(
      link: _link,
      child: OverlayPortal(
        controller: _overlay,
        overlayChildBuilder: _options,
        child: SizedBox(
          width: widget.width,
          child: SearchField(
            hint: widget.hint,
            controller: _controller,
            focusNode: _focus,
            onSubmitted: widget.onSubmitted,
          ),
        ),
      ),
    ),
  );
}

/// 站源切换按钮：显示随主题变化的星球图标（主题图标可视化）。
class _BallButton extends StatelessWidget {
  const _BallButton({required this.tooltip, required this.onPressed});
  final String tooltip;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final television = AppScope.of(context).television;
    return Tooltip(
      message: tooltip,
      child: FocusRing(
        radius: 999,
        child: IconButton(
          tooltip: tooltip,
          onPressed: onPressed,
          icon: ClipOval(
            child: Image.asset(
              _ballAsset(context),
              width: television ? 22 : 24,
              height: television ? 22 : 24,
              fit: BoxFit.cover,
              filterQuality: FilterQuality.high,
            ),
          ),
          style: IconButton.styleFrom(
            fixedSize: television ? const Size.square(40) : null,
            minimumSize: television ? const Size.square(40) : null,
          ),
        ),
      ),
    );
  }
}

/// 星气球按主题色号选预生成图片：星星始终保持纯白，只有球体换色。
/// 跟随系统取色时按主色的色相/饱和度匹配最接近的主题球。
String _ballAsset(BuildContext context) {
  final repo = AppScope.of(context).repository;
  final store = repo is NativeRepository ? repo.access : null;
  ThemeColor? color;
  if (store != null && !store.followSystemColor) {
    color = store.themeColor;
  } else {
    // 跟随系统色：用主题主色与系统主色的色相距离选最接近的球。
    final primary = HSLColor.fromColor(Theme.of(context).colorScheme.primary);
    if (primary.saturation < 0.15) {
      color = ThemeColor.white;
    } else {
      var best = double.infinity;
      for (final candidate in ThemeColor.values) {
        if (candidate == ThemeColor.white) continue;
        final seed = HSLColor.fromColor(Color(candidate.seed));
        var diff = (seed.hue - primary.hue).abs();
        if (diff > 180) diff = 360 - diff;
        if (diff < best) {
          best = diff;
          color = candidate;
        }
      }
    }
  }
  final selected = color ?? ThemeColor.star;
  if (selected == ThemeColor.star) return 'assets/images/star_ball.png';
  return 'assets/images/star_ball_${selected.name}.png';
}
