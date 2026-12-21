import 'dart:async';
import 'dart:ui' show ImageFilter;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../download_converter.dart';
import '../../merge_queue.dart';
import '../../download_overview.dart';
import '../../explore_feed.dart';
import '../../follow_updater.dart';
import '../../local_store.dart';
import '../../models.dart';
import '../app_scope.dart';
import '../explore/explore_page.dart';
import '../explore/source_actions.dart';
import '../find/find_page.dart';
import '../follow/follow_page.dart';
import '../history/history_page.dart';
import '../mine/mine_page.dart';
import '../recommend/recommend_page.dart';
import '../search/search_tab.dart';
import '../update_prompt.dart';
import '../modules/module_install.dart';
import '../widgets/bar_button.dart';
import '../theme/motion.dart';
import '../widgets/focus_ring.dart';
import '../widgets/motion/motion_widgets.dart';
import '../widgets/source_bar.dart';

enum AppTab {
  explore('首页', Icons.home_outlined, Icons.home_rounded),
  recommend('推荐', Icons.auto_awesome_outlined, Icons.auto_awesome_rounded),
  search('搜索', Icons.search_rounded, Icons.search_rounded),
  find('找剧', Icons.explore_outlined, Icons.explore_rounded),
  follow('追剧', Icons.bookmark_border_rounded, Icons.bookmark_rounded),
  history('历史', Icons.history_rounded, Icons.history_rounded),
  mine('我的', Icons.person_outline_rounded, Icons.person_rounded);

  const AppTab(this.label, this.icon, this.selectedIcon);
  final String label;
  final IconData icon;
  final IconData selectedIcon;
}

Future<T?> openPage<T>(BuildContext context, WidgetBuilder builder) =>
    Navigator.of(
      context,
      rootNavigator: switch (AppScope.formFactorOf(context)) {
        FormFactor.phone || FormFactor.television => true,
        FormFactor.pad || FormFactor.window => false,
      },
    ).push(MaterialPageRoute<T>(builder: builder));

class ShellForeground extends InheritedWidget {
  const ShellForeground({
    super.key,
    required this.foreground,
    required super.child,
  });
  final bool foreground;

  static bool of(BuildContext context) =>
      context
          .dependOnInheritedWidgetOfExactType<ShellForeground>()
          ?.foreground ??
      true;

  @override
  bool updateShouldNotify(ShellForeground oldWidget) =>
      foreground != oldWidget.foreground;
}

class ShellBars extends InheritedNotifier<ValueNotifier<bool>> {
  const ShellBars({super.key, required super.notifier, required super.child});

  static bool shown(BuildContext context) =>
      context
          .dependOnInheritedWidgetOfExactType<ShellBars>()
          ?.notifier
          ?.value ??
      true;
}

class HideOnScroll extends StatelessWidget {
  const HideOnScroll({super.key, required this.alignment, required this.child});
  final Alignment alignment;
  final Widget child;

  @override
  Widget build(BuildContext context) => ClipRect(
    child: AnimatedAlign(
      alignment: alignment,
      heightFactor: ShellBars.shown(context) ? 1 : 0,
      duration: Motion.of(context, Motion.medium),
      curve: Motion.standard,
      child: child,
    ),
  );
}

class AppShell extends StatefulWidget {
  const AppShell({super.key, required this.store});
  final LocalStore store;

  @override
  State<AppShell> createState() => AppShellState();
}

class AppShellState extends State<AppShell> {
  bool get canPopCurrentTab => _navigator?.canPop() ?? false;

  Future<bool> popCurrentTab() async {
    final navigator = _navigator;
    if (navigator == null || !navigator.canPop()) return false;
    return navigator.maybePop();
  }
  final _heroes = [
    for (final _ in AppTab.values) MaterialApp.createMaterialHeroController(),
  ];
  final _navigators = [
    for (final _ in AppTab.values) GlobalKey<NavigatorState>(),
  ];
  final _tabFocus = [for (final _ in AppTab.values) FocusNode()];
  final _tabScrolls = [for (final _ in AppTab.values) ScrollController()];
  final _followEntry = FocusNode();
  final _mineEntry = FocusNode();
  final _header = FocusNode();
  final _televisionTabs = GlobalKey();
  final _explore = GlobalKey<ExplorePageState>();
  final _search = GlobalKey<SearchTabState>();
  static const _revealVelocity = 400.0;
  final _barsShown = ValueNotifier(true);
  final _scrollClock = Stopwatch()..start();
  var _scrollVelocity = VelocityTracker.withKind(PointerDeviceKind.touch);
  var _tab = AppTab.explore;
  bool _startupTabApplied = false;
  var _headerFocused = false;
  FocusNode? _lastFocus;
  Timer? _exitWindow;
  DownloadOverview? _downloads;
  DownloadConverter? _converter;
  MergeQueue? _merges;
  FollowUpdater? _followUpdater;
  ExploreFeed? _exploreFeed;

  NavigatorState? get _navigator => _navigators[_tab.index].currentState;

  @override
  void initState() {
    super.initState();
    FocusManager.instance.addListener(_followFocus);
    dramaTagJump.addListener(_onDramaTagJump);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      unawaited(offerRestoredModules(context, widget.store));
      runStartupChecks(context, widget.store);
    });
  }

  /// 详情页点标签：回首页 → 切到该剧站源 → 优先选同名分类频道，
  /// 匹配不到则打开该站源内按标签词的搜索页。
  Future<void> _onDramaTagJump() async {
    final seq = dramaTagJump.value;
    final source = dramaTagPayload.source;
    final tag = dramaTagPayload.tag;
    if (source.isEmpty || tag.isEmpty) return;
    final feed = _exploreFeed;
    if (feed == null) return;
    // 先切回首页；详情页已在发信号处自行 pop。
    _select(AppTab.explore);
    final category = await feed.matchCategoryForTag(source, tag);
    // 期间又发了新的跳转请求，丢弃这次的旧结果。
    if (seq != dramaTagJump.value || !mounted) return;
    if (category != null) {
      feed.select(category.id);
      return;
    }
    // 没有同名分类频道：退化为该站源内按标签词搜索。
    final site = SourceSite.byId(source);
    unawaited(openSearch(context, widget.store, site, query: tag));
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _downloads ??= DownloadOverview(
      AppScope.of(context).repository,
      widget.store,
    );
    _converter ??= DownloadConverter(
      AppScope.of(context).repository,
      _downloads!,
    );
    _merges ??= MergeQueue(AppScope.of(context).repository)
      ..onFinished = _mergeFinished;
    _followUpdater ??= FollowUpdater(
      AppScope.of(context).repository,
      widget.store,
    )..start();
    _exploreFeed ??= ExploreFeed(
      AppScope.of(context).repository,
      widget.store,
    );
  }

  @override
  void dispose() {
    FocusManager.instance.removeListener(_followFocus);
    dramaTagJump.removeListener(_onDramaTagJump);
    for (final node in _tabFocus) {
      node.dispose();
    }
    for (final scroll in _tabScrolls) {
      scroll.dispose();
    }
    for (final hero in _heroes) {
      hero.dispose();
    }
    _followEntry.dispose();
    _mineEntry.dispose();
    _header.dispose();
    _barsShown.dispose();
    _exitWindow?.cancel();
    _converter?.dispose();
    _merges?.dispose();
    _downloads?.dispose();
    _followUpdater?.dispose();
    _exploreFeed?.dispose();
    super.dispose();
  }

  List<AppTab> get _tabs {
    // 「推荐」入口受外观开关控制（外观 → 显示推荐入口）。
    final showRecommend = widget.store.showRecommendTab;
    if (AppScope.formFactorOf(context) == FormFactor.phone) {
      // 手机端底部胶囊：「首页、推荐、找剧、我的」；「推荐」在首页与找剧之间，
      // 「搜索」单独做成右侧圆形按钮。
      return [
        AppTab.explore,
        if (showRecommend) AppTab.recommend,
        AppTab.find,
        AppTab.mine,
      ];
    }
    final television = AppScope.of(context).television;
    // 电视端保持原样（追剧/历史分开，且不因显示模式变动）。
    if (television) {
      return [
        AppTab.explore,
        if (showRecommend) AppTab.recommend,
        AppTab.follow,
        AppTab.mine,
      ];
    }
    final form = AppScope.formFactorOf(context);
    if (form == FormFactor.pad) {
      // 平板与手机一致：胶囊菜单为「首页、推荐、找剧、我的」四项，搜索由右侧
      // 独立圆钮提供（竖屏底部 dock 自带搜索圆钮）。横屏走左侧栏时没有独立
      // 圆钮，因此在侧栏补一项搜索——点它仍走 _tap → _openSearch。
      // 用「找剧」FindPage 聚合 历史/追剧/限制级历史/限制级追剧。
      final landscape =
          MediaQuery.orientationOf(context) == Orientation.landscape;
      // 横屏左侧栏从上到下：首页、推荐、找剧(追剧)、我的、搜索。
      // 搜索由竖屏的独立圆钮改为侧栏末项，顺序与手机 dock 一致；
      // 竖屏 landscape=false 时不加搜索项，顺序不受影响。
      return [
        AppTab.explore,
        if (showRecommend) AppTab.recommend,
        AppTab.find,
        AppTab.mine,
        if (landscape) AppTab.search,
      ];
    }
    // 桌面窗口保持左侧栏 + 侧栏搜索项（find 聚合不变）。
    return [
      AppTab.explore,
      if (showRecommend) AppTab.recommend,
      AppTab.search,
      AppTab.find,
      AppTab.mine,
    ];
  }

  void _select(AppTab tab) {
    _barsShown.value = true;
    // 切到非推荐 tab 时，通知推荐页释放播放器（IndexedStack 会保活页面，
    // 不主动释放的话刷剧音频会在后台继续播放）。
    recommendActive.value = tab == AppTab.recommend;
    // 离开推荐页时复位全屏态，避免 dock 被隐藏后无法恢复。
    if (tab != AppTab.recommend) recommendFullscreen.value = false;
    setState(() => _tab = tab);
  }

  void _openSearch({String query = ''}) {
    HapticFeedback.mediumImpact();
    _select(AppTab.search);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _search.currentState?.open(query);
    });
  }

  bool _scrolled(ScrollNotification notification) {
    final metrics = notification.metrics;
    if (metrics.axis != Axis.vertical) return false;
    if (notification is ScrollStartNotification) {
      _scrollVelocity = VelocityTracker.withKind(PointerDeviceKind.touch);
    }
    if (metrics.pixels <= metrics.minScrollExtent) {
      _barsShown.value = true;
    } else if (notification is ScrollUpdateNotification &&
        !metrics.outOfRange) {
      _scrollVelocity.addPosition(
        _scrollClock.elapsed,
        Offset(0, metrics.pixels),
      );
      final delta = notification.scrollDelta ?? 0;
      if (delta > 0) {
        _barsShown.value = false;
      } else if (delta < 0) {
        final velocity =
            _scrollVelocity.getVelocityEstimate()?.pixelsPerSecond.dy ?? 0;
        if (-velocity >= _revealVelocity) _barsShown.value = true;
      }
    }
    return false;
  }

  void _tap(AppTab tab) {
    HapticFeedback.mediumImpact();
    if (tab == AppTab.search) return _openSearch();
    if (tab == AppTab.mine) widget.store.noteMineTabOpened();
    if (tab != _tab) return _select(tab);
    final navigator = _navigator;
    if (navigator != null && navigator.canPop()) {
      return navigator.popUntil((route) => route.isFirst);
    }
    if (tab == AppTab.explore) return _explore.currentState?.reselect();
    for (final position in _tabScrolls[tab.index].positions) {
      if (position.pixels <= position.minScrollExtent) continue;
      unawaited(
        position.animateTo(
          position.minScrollExtent,
          duration: Motion.of(context, Motion.long),
          curve: Motion.enter,
        ),
      );
    }
  }

  void _mergeFinished(MergeTask task) {
    if (task.state == MergeState.cancelled) return;
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      SnackBar(
        content: Text(
          task.state == MergeState.done
              ? '「${task.fileName}」${task.message}'
              : '「${task.fileName}」合并失败：${task.message}',
        ),
      ),
    );
  }

  void _followFocus() {
    final previous = _lastFocus;
    final focused = _lastFocus = FocusManager.instance.primaryFocus;
    final index = _tabFocus.indexWhere((node) => node == focused);
    if (index < 0) return;
    if (previous?.ancestors.contains(_header) ?? false) {
      _select(AppTab.values[index]);
    } else if (index != _tab.index) {
      _tabFocus[_tab.index].requestFocus();
    }
  }

  Future<void> _back() async {
    final navigator = _navigator;
    if (navigator != null && await navigator.maybePop()) return;
    if (!mounted) return;
    final television = AppScope.of(context).television;
    if (_tab == AppTab.explore && (!television || _headerFocused)) {
      _armExit();
      return;
    }
    if (_tab == AppTab.explore) _explore.currentState?.refresh();
    _select(AppTab.explore);
    if (television) _tabFocus.first.requestFocus();
  }

  void _armExit() {
    const window = Duration(seconds: 2);
    setState(() {
      _exitWindow = Timer(window, () {
        if (mounted) setState(() => _exitWindow = null);
      });
    });
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        const SnackBar(content: Text('再按一次返回退出应用'), duration: window),
      );
  }

  Widget _root(AppTab tab) => switch (tab) {
    AppTab.explore => ExplorePage(
      key: _explore,
      store: widget.store,
      feed: _exploreFeed,
    ),
    AppTab.recommend => RecommendPage(store: widget.store),

    AppTab.search => SearchTab(
      key: _search,
      store: widget.store,
      feed: _exploreFeed,
      onCancel: () => _select(AppTab.explore),
    ),
    AppTab.find => FindPage(
      store: widget.store,
      entryFocus: _followEntry,
      onExitUp: _tabFocus[AppTab.find.index].requestFocus,
      onOpenSearch: () => _openSearch(),
    ),
    AppTab.follow => FollowPage(
      store: widget.store,
      entryFocus: _followEntry,
      onExitUp: _tabFocus[AppTab.follow.index].requestFocus,
      onOpenSearch: () => _openSearch(),
    ),
    AppTab.history => HistoryPage(store: widget.store, root: true),
    AppTab.mine => MinePage(
      store: widget.store,
      downloads: _downloads!,
      converter: _converter!,
      merges: _merges!,
      entryFocus: _mineEntry,
      onExitUp: _tabFocus[AppTab.mine.index].requestFocus,
    ),
  };

  @override
  Widget build(BuildContext context) {
    final stack = NotificationListener<NavigationNotification>(
      onNotification: (_) {
        setState(() {});
        return false;
      },
      child: IndexedStack(
        index: _tab.index,
        children: [
          for (final tab in AppTab.values)
            _TabFade(
              selected: tab == _tab,
              child: HeroControllerScope(
                controller: _heroes[tab.index],
                child: Navigator(
                  key: _navigators[tab.index],
                  routeTraversalEdgeBehavior: TraversalEdgeBehavior.parentScope,
                  routeDirectionalTraversalEdgeBehavior:
                      TraversalEdgeBehavior.parentScope,
                  onGenerateInitialRoutes: (_, _) => [
                    MaterialPageRoute<void>(
                      builder: (_) => PrimaryScrollController(
                        controller: _tabScrolls[tab.index],
                        child: _root(tab),
                      ),
                    ),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
    final pages = ShellForeground(
      foreground: ModalRoute.of(context)?.isCurrent ?? true,
      child: stack,
    );
    final television = AppScope.of(context).television;
    if (!_startupTabApplied) {
      _startupTabApplied = true;
      final startup = AppTab.values.byName(widget.store.startupTab);
      if (startup != AppTab.explore) _tab = startup;
    }
    final tabs = _tabs;
    // 搜索/分类页不一定属于底部胶囊项，但仍是有效标签页（含作为启动页）。
    if (_tab != AppTab.search &&
        _tab != AppTab.find &&
        !tabs.contains(_tab)) {
      _tab = AppTab.explore;
    }
    // 同步推荐页激活状态（含冷启动直接落在推荐 tab 的情况）。
    // 用 postFrame 延迟，避免在 build 中 notifyListeners 引发重入。
    final activeRecommend = _tab == AppTab.recommend;
    if (recommendActive.value != activeRecommend) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) recommendActive.value = activeRecommend;
      });
    }
    final covered = _navigator?.canPop() ?? false;
    return PopScope(
      canPop:
          _exitWindow != null &&
          _tab == AppTab.explore &&
          !covered &&
          (!television || _headerFocused),
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _back();
      },
      child: switch (AppScope.formFactorOf(context)) {
        FormFactor.phone => ShellBars(
          notifier: _barsShown,
          child: Scaffold(
            body: Stack(
              children: [
                Positioned.fill(
                  child: NotificationListener<ScrollNotification>(
                    onNotification: _scrolled,
                    child: pages,
                  ),
                ),
                if (!covered)
                  ValueListenableBuilder<bool>(
                    valueListenable: recommendFullscreen,
                    // 必须用 Positioned 包裹：Stack 里的非定位子元素会被摆到
                    // 左上角（topStart），导致底部胶囊菜单跑到屏幕顶部。
                    // 全屏时保留一个零尺寸的 Positioned 占位即可，不要返回
                    // 裸 SizedBox.shrink()（那同样是非定位子元素）。
                    builder: (context, fullscreen, _) => Positioned(
                      left: 0,
                      right: 0,
                      bottom: 0,
                      child: fullscreen
                          ? const SizedBox.shrink()
                          : _PhoneDock(
                              tabs: tabs,
                              selected: _tab,
                              badged: _badged,
                              onTap: _tap,
                              onSearch: () => _openSearch(),
                            ),
                    ),
                  ),
              ],
            ),
          ),
        ),
        // 平板按屏幕方向分流：竖屏用与手机一致的底部胶囊 dock，横屏用左侧栏。
        // ——复用同一个 _PhoneDock 组件，不新增/改动手机分支的任何代码。
        FormFactor.pad => MediaQuery.orientationOf(context) ==
                Orientation.portrait
            ? _padDockShell(pages, tabs, covered)
            : _wide(pages, covered: covered),
        FormFactor.window => _wide(pages),
        FormFactor.television => Scaffold(
          body: SafeArea(
            child: Column(
              children: [
                if (!covered)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(
                      televisionInset,
                      27,
                      televisionInset,
                      8,
                    ),
                    child: Focus(
                      focusNode: _header,
                      canRequestFocus: false,
                      skipTraversal: true,
                      onFocusChange: (focused) =>
                          setState(() => _headerFocused = focused),
                      onKeyEvent: (_, event) {
                        final entry = switch (_tab) {
                          AppTab.follow || AppTab.find => _followEntry,
                          AppTab.mine => _mineEntry,
                          AppTab.explore ||
                          AppTab.history ||
                          AppTab.search ||
                          AppTab.recommend => null,
                        };
                        if (event is KeyUpEvent ||
                            event.logicalKey != LogicalKeyboardKey.arrowDown ||
                            entry?.context == null) {
                          return KeyEventResult.ignored;
                        }
                        revealFocus(entry!);
                        return KeyEventResult.handled;
                      },
                      child: _televisionHeader(),
                    ),
                  ),
                Expanded(child: pages),
              ],
            ),
          ),
        ),
      },
    );
  }

  Widget _badged(AppTab tab, Widget icon) => tab == AppTab.mine
      ? _DownloadBadge(downloads: _downloads!, child: icon)
      : icon;

  Widget _televisionHeader() {
    final tabs = Row(
      key: _televisionTabs,
      spacing: 6,
      children: [
        for (final tab in _tabs)
          _TelevisionTab(
            tab: tab,
            selected: tab == _tab,
            focusNode: _tabFocus[tab.index],
            onTap: () => _select(tab),
          ),
      ],
    );
    final store = widget.store;
    if (store.source.isEmpty) {
      return SizedBox(height: 48, child: tabs);
    }
    final source = SourceSite.byId(store.source);
    return SourceBar(
      source: source.name,
      televisionLeading: tabs,
      onSwitchSource: (anchor) => pickSource(anchor, store),
      onOpenSearch: () => openSearch(context, store, source),
      onSearchSubmitted: (query) =>
          openSearch(context, store, source, query: query),
    );
  }

  /// 平板竖屏外壳：与手机底部胶囊 dock 完全同构（复用 _PhoneDock / ShellBars /
  /// _SearchCircleButton / 全屏隐藏逻辑），仅在此处新建一份调用，不改手机分支。
  /// 导航状态（_tab、各 Navigator 栈）都保存在本 State，横竖屏切换不会丢失。
  Widget _padDockShell(Widget pages, List<AppTab> tabs, bool covered) {
    return ShellBars(
      notifier: _barsShown,
      child: Scaffold(
        body: Stack(
          children: [
            Positioned.fill(
              child: NotificationListener<ScrollNotification>(
                onNotification: _scrolled,
                child: pages,
              ),
            ),
            if (!covered)
              ValueListenableBuilder<bool>(
                valueListenable: recommendFullscreen,
                builder: (context, fullscreen, _) => Positioned(
                  left: 0,
                  right: 0,
                  bottom: 0,
                  child: fullscreen
                      ? const SizedBox.shrink()
                      : _PhoneDock(
                          tabs: tabs,
                          selected: _tab,
                          badged: _badged,
                          onTap: _tap,
                          onSearch: () => _openSearch(),
                        ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _wide(Widget pages, {bool covered = false}) {
    final roomy = MediaQuery.sizeOf(context).width >= 840;
    final expanded = roomy && widget.store.sideBarExpanded;
    final body = Expanded(
      child: RepaintBoundary(
        child: Builder(
          builder: (context) => MediaQuery.removePadding(
            context: context,
            removeLeft: true,
            child: pages,
          ),
        ),
      ),
    );
    // iPad 横屏：推荐刷剧进入全屏、或点进详情页时隐藏左侧栏，让播放器/
    // 详情页独占屏幕（与竖屏 dock / 手机端 covered 隐藏一致）。
    // 仅真平板生效（covered 默认 false，桌面窗口调用的 _wide 不受影响）。
    final pad = AppScope.formFactorOf(context) == FormFactor.pad &&
        MediaQuery.sizeOf(context).shortestSide >= 600;
    return Scaffold(
      body: ValueListenableBuilder<bool>(
        valueListenable: recommendFullscreen,
        builder: (context, fullscreen, _) => Row(
          children: [
            if (!pad || (!fullscreen && !covered))
              _SideBar(
                tabs: _tabs,
                selected: _tab,
                // iPad 横屏侧栏紧凑化：固定显示图标+名称、去掉三条杠折叠按钮。
                // 桌面窗口保持原可折叠行为。
                expanded: pad ? true : expanded,
                rail: pad,
                badged: _badged,
                onSelect: _tap,
                onToggle: pad
                    ? null
                    : roomy
                    ? () => widget.store.setSideBarExpanded(!expanded)
                    : null,
              ),
            body,
          ],
        ),
      ),
    );
  }
}

typedef _SideMetrics = ({
  double width,
  double inset,
  double top,
  double menuGap,
  double spacing,
  double itemHeight,
  double iconSize,
  double labelSize,
  EdgeInsets labelPadding,
});

_SideMetrics _sideMetrics({required bool desktop, required bool expanded}) =>
    desktop
    ? (
        width: expanded ? 240 : 80,
        inset: 12,
        top: 12,
        menuGap: 8,
        spacing: 4,
        itemHeight: 48,
        iconSize: 22,
        labelSize: 14,
        labelPadding: const EdgeInsets.fromLTRB(17, 0, 16, 0),
      )
    : (
        width: expanded ? 232 : 88,
        inset: 16,
        top: 8,
        menuGap: 12,
        spacing: 4,
        itemHeight: 56,
        iconSize: 24,
        labelSize: 15,
        labelPadding: const EdgeInsets.fromLTRB(16, 0, 20, 0),
      );

class _TabFade extends StatelessWidget {
  const _TabFade({required this.selected, required this.child});
  final bool selected;
  final Widget child;

  @override
  Widget build(BuildContext context) => AnimatedOpacity(
    opacity: selected ? 1 : 0,
    duration: selected ? Motion.of(context, Motion.medium) : Duration.zero,
    curve: Motion.enter,
    child: child,
  );
}

class _SideBar extends StatefulWidget {
  const _SideBar({
    required this.tabs,
    required this.selected,
    required this.expanded,
    required this.badged,
    required this.onSelect,
    this.onToggle,
    this.rail = false,
  });
  final List<AppTab> tabs;
  final AppTab selected;
  final bool expanded;
  final Widget Function(AppTab tab, Widget icon) badged;
  final ValueChanged<AppTab> onSelect;
  final VoidCallback? onToggle;
  /// iPad 横屏紧凑侧栏：固定显示图标+名称、去掉三条杠折叠按钮、收窄宽度。
  final bool rail;

  @override
  State<_SideBar> createState() => _SideBarState();
}

class _SideBarState extends State<_SideBar> {
  bool? _desktop;
  bool _roomy = false;

  @override
  Widget build(BuildContext context) {
    final desktop = AppScope.formFactorOf(context) == FormFactor.window;
    final roomy = widget.onToggle != null;
    final animate = _desktop == desktop && _roomy == roomy;
    _desktop = desktop;
    _roomy = roomy;
    final expanded = widget.expanded;
    final onToggle = widget.onToggle;
    final rail = widget.rail;
    var metrics = _sideMetrics(desktop: desktop, expanded: expanded);
    if (rail) {
      // iPad 横屏紧凑侧栏：固定展开宽度，去掉图标与名称之间过大的留白。
      metrics = (
        width: 116,
        inset: 10,
        top: 6,
        menuGap: 0,
        spacing: 2,
        itemHeight: 46,
        iconSize: 22,
        labelSize: 14,
        labelPadding: const EdgeInsets.fromLTRB(10, 0, 8, 0),
      );
    }
    return Material(
      color: Theme.of(context).colorScheme.surfaceContainer,
      child: SafeArea(
        right: false,
        child: AnimatedContainer(
          key: const ValueKey('side-bar'),
          duration: animate
              ? Motion.of(context, expanded ? Motion.long : Motion.medium)
              : Duration.zero,
          curve: expanded ? Motion.enter : Motion.exit,
          width: metrics.width,
          child: Padding(
            padding: EdgeInsets.fromLTRB(
              metrics.inset,
              metrics.top,
              metrics.inset,
              12,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: metrics.spacing,
              children: [
                // iPad 紧凑侧栏（rail）不渲染三条杠折叠按钮及其空白占位。
                // 桌面窗口（非 rail）保持原有占位逻辑不变（含 onToggle 为空
                // 时仍占空块），避免影响桌面表现。
                if (!rail)
                  Padding(
                    padding: EdgeInsets.only(bottom: metrics.menuGap),
                    child: Align(
                      alignment: Alignment.centerLeft,
                      child: SizedBox(
                        width: 56,
                        height: 48,
                        child: onToggle == null
                            ? null
                            : Center(
                                child: BarButton(
                                  icon: Icons.menu_rounded,
                                  tooltip: expanded ? '收起侧栏' : '展开侧栏',
                                  onPressed: onToggle,
                                ),
                              ),
                      ),
                    ),
                  ),
                for (final tab in widget.tabs)
                  _SideItem(
                    tab: tab,
                    selected: tab == widget.selected,
                    expanded: expanded,
                    metrics: metrics,
                    badged: widget.badged,
                    onTap: () => widget.onSelect(tab),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _SideItem extends StatelessWidget {
  const _SideItem({
    required this.tab,
    required this.selected,
    required this.expanded,
    required this.metrics,
    required this.badged,
    required this.onTap,
  });
  final AppTab tab;
  final bool selected;
  final bool expanded;
  final _SideMetrics metrics;
  final Widget Function(AppTab tab, Widget icon) badged;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final color = selected
        ? colors.onSecondaryContainer
        : colors.onSurfaceVariant;
    final icon = badged(
      tab,
      ToggleIconSwitcher(
        child: Icon(
          selected ? tab.selectedIcon : tab.icon,
          key: ValueKey(selected),
          color: color,
          size: metrics.iconSize,
        ),
      ),
    );
    final duration = Motion.of(context, Motion.medium);
    final item = AnimatedContainer(
      duration: duration,
      curve: Motion.standard,
      clipBehavior: Clip.antiAlias,
      decoration: ShapeDecoration(
        shape: const StadiumBorder(),
        color: selected ? colors.secondaryContainer : Colors.transparent,
      ),
      child: Material(
        type: MaterialType.transparency,
        child: InkWell(
          key: ValueKey('nav-${tab.name}'),
          onTap: onTap,
          child: SizedBox(
            height: metrics.itemHeight,
            child: Padding(
              padding: EdgeInsets.only(left: metrics.labelPadding.left),
              child: Row(
                children: [
                  icon,
                  const SizedBox(width: 12),
                  Expanded(
                    child: ExcludeSemantics(
                      excluding: !expanded,
                      child: AnimatedOpacity(
                        opacity: expanded ? 1 : 0,
                        alwaysIncludeSemantics: true,
                        duration: Motion.of(context, Motion.short),
                        curve: expanded
                            ? const Interval(0.4, 1, curve: Motion.enter)
                            : Motion.exit,
                        child: AnimatedDefaultTextStyle(
                          duration: duration,
                          curve: Motion.standard,
                          style: theme.textTheme.titleSmall!.copyWith(
                            fontSize: metrics.labelSize,
                            fontWeight: selected
                                ? FontWeight.w700
                                : FontWeight.w500,
                            color: color,
                          ),
                          child: Padding(
                            padding: EdgeInsets.only(
                              right: metrics.labelPadding.right,
                            ),
                            child: Text(
                              tab.label,
                              maxLines: 1,
                              softWrap: false,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    return Semantics(
      selected: selected,
      child: FocusRing(
        radius: metrics.itemHeight / 2,
        child: expanded ? item : Tooltip(message: tab.label, child: item),
      ),
    );
  }
}

/// 手机端底部停靠区：左侧胶囊导航栏（首页/找剧/我的）+ 右侧独立圆形搜索按钮。
class _PhoneDock extends StatelessWidget {
  const _PhoneDock({
    required this.tabs,
    required this.selected,
    required this.badged,
    required this.onTap,
    required this.onSearch,
  });
  final List<AppTab> tabs;
  final AppTab selected;
  final Widget Function(AppTab tab, Widget icon) badged;
  final ValueChanged<AppTab> onTap;
  final VoidCallback onSearch;

  @override
  Widget build(BuildContext context) {
    final bottomInset = MediaQuery.paddingOf(context).bottom;
    return Padding(
      padding: EdgeInsets.fromLTRB(16, 4, 16, bottomInset + 4),
      child: Row(
        children: [
          Expanded(
            child: _FloatingPillBar(
              tabs: tabs,
              selected: selected,
              badged: badged,
              onTap: onTap,
            ),
          ),
          const SizedBox(width: 12),
          _SearchCircleButton(onTap: onSearch),
        ],
      ),
    );
  }
}

class _SearchCircleButton extends StatelessWidget {
  const _SearchCircleButton({required this.onTap});
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final dark = theme.brightness == Brightness.dark;
    return Container(
      width: 62,
      height: 62,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: dark ? 0.4 : 0.16),
            blurRadius: 24,
            offset: const Offset(0, 10),
          ),
        ],
      ),
      child: ClipOval(
        child: BackdropFilter(
          filter: ImageFilter.blur(sigmaX: 22, sigmaY: 22),
          child: Material(
            color: dark
                ? colors.surfaceContainerHighest.withValues(alpha: 0.5)
                : colors.surface.withValues(alpha: 0.42),
            shape: CircleBorder(
              side: BorderSide(
                color: dark
                    ? Colors.white.withValues(alpha: 0.12)
                    : Colors.white.withValues(alpha: 0.5),
              ),
            ),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              onTap: onTap,
              child: SizedBox(
                width: 62,
                height: 62,
                child: Icon(
                  Icons.search_rounded,
                  size: 26,
                  color: colors.primary,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _FloatingPillBar extends StatelessWidget {
  const _FloatingPillBar({
    required this.tabs,
    required this.selected,
    required this.badged,
    required this.onTap,
  });
  final List<AppTab> tabs;
  final AppTab selected;
  final Widget Function(AppTab tab, Widget icon) badged;
  final ValueChanged<AppTab> onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final dark = theme.brightness == Brightness.dark;
    return ClipRRect(
      borderRadius: BorderRadius.circular(28),
      child: BackdropFilter(
        filter: ImageFilter.blur(sigmaX: 22, sigmaY: 22),
        child: Container(
          height: 62,
          decoration: BoxDecoration(
            color: dark
                ? colors.surfaceContainerHighest.withValues(alpha: 0.5)
                : colors.surface.withValues(alpha: 0.42),
            borderRadius: BorderRadius.circular(28),
            border: Border.all(
              color: dark
                  ? Colors.white.withValues(alpha: 0.12)
                  : Colors.white.withValues(alpha: 0.5),
            ),
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (final tab in tabs)
                Expanded(
                  child: _FloatingPillItem(
                    tab: tab,
                    selected: tab == selected,
                    badged: badged,
                    onTap: () => onTap(tab),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _FloatingPillItem extends StatelessWidget {
  const _FloatingPillItem({
    required this.tab,
    required this.selected,
    required this.badged,
    required this.onTap,
  });
  final AppTab tab;
  final bool selected;
  final Widget Function(AppTab tab, Widget icon) badged;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final color = selected ? colors.primary : colors.onSurfaceVariant;
    final icon = badged(
      tab,
      Icon(
        selected ? tab.selectedIcon : tab.icon,
        size: 24,
        color: selected ? colors.onPrimary : color,
      ),
    );
    return Semantics(
      selected: selected,
      button: true,
      label: tab.label,
      child: InkWell(
        key: ValueKey('nav-${tab.name}'),
        onTap: onTap,
        borderRadius: BorderRadius.circular(20),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            AnimatedContainer(
              duration: Motion.of(context, Motion.medium),
              curve: Motion.standard,
              width: 46,
              height: 30,
              decoration: BoxDecoration(
                color: selected ? colors.primary : Colors.transparent,
                borderRadius: BorderRadius.circular(15),
              ),
              alignment: Alignment.center,
              child: icon,
            ),
            const SizedBox(height: 3),
            Text(
              tab.label,
              style: TextStyle(
                fontSize: 11,
                height: 1,
                fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                color: color,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _DownloadBadge extends StatelessWidget {
  const _DownloadBadge({required this.downloads, required this.child});
  final DownloadOverview downloads;
  final Widget child;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: downloads,
    builder: (context, child) {
      final count = downloads.active;
      return Badge(
        isLabelVisible: count > 0,
        label: ToggleIconSwitcher(
          child: Text(
            count > 99 ? '99+' : '$count',
            key: ValueKey(count > 99 ? 100 : count),
          ),
        ),
        child: child,
      );
    },
    child: child,
  );
}

class _TelevisionTab extends StatelessWidget {
  const _TelevisionTab({
    required this.tab,
    required this.selected,
    required this.focusNode,
    required this.onTap,
  });
  final AppTab tab;
  final bool selected;
  final FocusNode focusNode;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Semantics(
      selected: selected,
      child: FocusPill(
        focusNode: focusNode,
        selected: selected,
        textStyle: theme.textTheme.titleMedium?.copyWith(
          fontSize: 16,
          fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
          color: theme.colorScheme.onSurfaceVariant,
        ),
        child: InkWell(
          key: ValueKey('nav-${tab.name}'),
          focusNode: focusNode,
          autofocus: tab == AppTab.explore,
          focusColor: Colors.transparent,
          onTap: onTap,
          child: Container(
            height: 40,
            padding: const EdgeInsets.symmetric(horizontal: 18),
            alignment: Alignment.center,
            child: Text(tab.label),
          ),
        ),
      ),
    );
  }
}
