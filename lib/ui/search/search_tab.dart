import 'dart:async';

import 'package:flutter/material.dart';

import '../../aggregate_search.dart';
import '../../core_bridge.dart';
import '../../drama_feed.dart';
import '../../explore_feed.dart';
import '../../local_store.dart';
import '../../models.dart';
import '../../ranking_models.dart';
import '../../source_catalog.dart';
import '../app_scope.dart';
import '../player/playback_launcher.dart';
import '../widgets/cover_image.dart';
import '../widgets/drama_grid.dart';
import '../widgets/drama_tile.dart';
import '../widgets/follow_button.dart';
import '../widgets/search_field.dart';
import '../widgets/status_view.dart';

/// 手机端「搜索」标签页：顶部搜索框 + 站源切换 + 默认首页资源，提交后显示搜索结果。
class SearchTab extends StatefulWidget {
  const SearchTab({super.key, required this.store, this.onCancel, this.feed});
  final LocalStore store;

  /// 点击「取消」返回首页。
  final VoidCallback? onCancel;

  /// 可选：由 AppShell 共享的首页数据源。
  final ExploreFeed? feed;

  @override
  State<SearchTab> createState() => SearchTabState();
}

class SearchTabState extends State<SearchTab> {
  final _controller = TextEditingController();
  final _focus = FocusNode();
  ExploreFeed? _explore;
  DramaFeed? _results;
  String _submitted = '';
  bool _ready = false;
  late AppRepository _repository;
  List<RankingItem> _hot = const [];
  int _hotGeneration = 0;

  // 搜索联想（预先判断）
  List<String> _suggestions = const [];
  Timer? _debounce;
  int _suggestion = 0;

  // 聚合搜索：结果在当前页按站点分组展示，不跳转新页面。
  final List<_AggregateSiteResult> _aggregateResults = [];
  String _aggregateQuery = '';

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_ready) return;
    _ready = true;
    _repository = AppScope.of(context).repository;
    _explore ??= widget.feed ?? ExploreFeed(_repository, widget.store);
    unawaited(_loadHot());
  }

  Future<void> _loadHot() async {
    final generation = ++_hotGeneration;
    try {
      final boards = await _repository.rankingBoards();
      final sourceBoards = [
        for (final board in boards)
          if (board.source == widget.store.source) board,
      ];
      final hotBoard =
          sourceBoards
              .where(
                (board) =>
                    board.name.contains('热') ||
                    board.name.contains('搜') ||
                    board.id.contains('hot'),
              )
              .firstOrNull ??
          sourceBoards.firstOrNull;
      if (hotBoard == null) return;
      final page = await _repository.rankings(hotBoard);
      if (!mounted || generation != _hotGeneration) return;
      setState(() => _hot = page.items.take(8).toList());
    } catch (_) {}
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _suggestion++;
    unawaited(_repository.cancelSuggestions());
    _results?.dispose();
    _clearAggregateResults();
    _aggregatePool.dispose();
    if (widget.feed == null) _explore?.dispose();
    _controller.dispose();
    _focus.dispose();
    super.dispose();
  }

  /// 由 AppShell 调用：切到搜索页时聚焦；带关键词时直接搜索。
  /// 不带关键词时回到默认视图（最近搜索 / 大家都在搜），避免停留在上次结果。
  void open(String query) {
    if (!mounted) return;
    if (query.trim().isEmpty) {
      _results?.dispose();
      _results = null;
      _clearAggregateResults();
      _debounce?.cancel();
      _suggestion++;
      _suggestions = const [];
      if (_submitted.isNotEmpty) {
        _submitted = '';
        _controller.clear();
      }
      setState(() {});
      _focus.requestFocus();
      return;
    }
    _submit(query);
  }

  /// 输入时请求联想词，250ms 防抖 + 竞态保护，避免快速输入串结果。
  void _changed(String text) {
    _debounce?.cancel();
    final query = text.trim();
    final generation = ++_suggestion;
    final source = SourceSite.byId(widget.store.source);
    if (query.isEmpty || !source.searchSuggestions) {
      setState(() => _suggestions = const []);
      return;
    }
    _debounce = Timer(const Duration(milliseconds: 250), () async {
      try {
        final items = await _repository.suggestions(source.id, query);
        if (mounted && generation == _suggestion) {
          setState(() => _suggestions = items);
        }
      } catch (_) {}
    });
  }

  /// 把联想词里命中的查询片段标成主题色并加粗，与官方搜索页一致。
  Widget _highlight(String item) {
    final keyword = _controller.text.trim();
    final theme = Theme.of(context);
    final base = theme.textTheme.bodyLarge;
    if (keyword.isEmpty) return Text(item, style: base);
    final lower = item.toLowerCase();
    final needle = keyword.toLowerCase();
    final spans = <TextSpan>[];
    var start = 0;
    while (start < item.length) {
      final found = lower.indexOf(needle, start);
      if (found < 0) {
        spans.add(TextSpan(text: item.substring(start)));
        break;
      }
      if (found > start) {
        spans.add(TextSpan(text: item.substring(start, found)));
      }
      spans.add(
        TextSpan(
          text: item.substring(found, found + keyword.length),
          style: TextStyle(
            color: theme.colorScheme.primary,
            fontWeight: FontWeight.w700,
          ),
        ),
      );
      start = found + keyword.length;
    }
    return RichText(
      text: TextSpan(
        style: base?.copyWith(color: theme.colorScheme.onSurface),
        children: spans,
      ),
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
    );
  }

  /// 联想词列表：键盘输入但尚未提交时显示，替代默认首页资源。
  Widget _suggestionsBody(BuildContext context, double inset, bool television) {
    return ListView(
      key: const ValueKey('suggest'),
      padding: EdgeInsets.fromLTRB(
        television ? televisionInset : inset,
        8,
        television ? televisionInset : inset,
        _bottomClearance(context, television),
      ),
      children: [
        for (final item in _suggestions)
          ListTile(
            leading: const Icon(Icons.search_rounded),
            title: _highlight(item),
            onTap: () => _submit(item),
          ),
      ],
    );
  }

  void _submit(String text) {
    final query = text.trim();
    if (query.isEmpty) return;
    unawaited(widget.store.rememberSearch(query).catchError((Object _) {}));
    if (widget.store.aggregateSearch) {
      // 聚合模式：结果在当前搜索页内按站点分组展示，不跳转新页面。
      _runAggregateSearch(query);
      return;
    }
    _runSearch(query);
  }

  /// 以当前资源（站源）执行搜索。切源后复用它重新搜索同一个目标。
  void _runSearch(String query) {
    _clearAggregateResults();
    _controller.text = query;
    _focus.unfocus();
    _results?.dispose();
    final catalog = SourceCatalog(
      _repository,
      SourceSite.byId(widget.store.source),
    );
    final results = _results = DramaFeed(
      load: (page, _) => catalog.search(query, page: page),
    );
    results.addListener(() {
      if (mounted) setState(() {});
    });
    unawaited(results.reload());
    _debounce?.cancel();
    _suggestion++;
    setState(() {
      _submitted = query;
      _suggestions = const [];
    });
  }

  /// 聚合搜索调度：一次搜索会覆盖十几个站源，全部同时下发会把原生层的
  /// 读请求名额（见 app_requests.go）占满，后面的站源直接收到
  /// 「正在处理的请求较多，请稍后重试」。这里排队，最多 6 个站源并行，
  /// 其余等名额空出来再补位，结果仍是逐站点亮；仍撞满名额时自动退避重试一次。
  static const _aggregateConcurrency = 6;
  late final AggregateSearchPool<_AggregateSiteResult> _aggregatePool =
      AggregateSearchPool<_AggregateSiteResult>(
        limit: _aggregateConcurrency,
        retryDelay: const Duration(milliseconds: 1200),
        keep: _aggregateResults.contains,
        run: (result) async {
          if (mounted && _aggregateResults.contains(result)) {
            setState(() {
              result.loading = true;
              result.error = '';
            });
          }
          await result.feed.reload(force: true);
        },
        isBusy: (result) {
          final error = result.feed.error;
          return error.contains('请求较多') || error.contains('请稍后重试');
        },
      );

  /// 释放聚合结果，切换模式 / 清空 / dispose 时调用。
  void _clearAggregateResults() {
    // 仍在路上的请求按站源定向取消，免得旧关键词占着原生层的读名额，
    // 又拖慢紧接着的新一轮搜索；首页/分类的目录请求不受影响。
    _aggregatePool.clear();
    if (_aggregateResults.isNotEmpty) {
      final ids = [for (final result in _aggregateResults) result.site.id];
      unawaited(
        _repository.cancelSearchCatalogs(ids).catchError((Object _) {}),
      );
    }
    for (final result in _aggregateResults) {
      result.dispose();
    }
    _aggregateResults.clear();
    _aggregateQuery = '';
  }

  /// 聚合模式：同时搜索所有可用站源，结果在当前页按站点分组展示。
  void _runAggregateSearch(String query) {
    _controller.text = query;
    _focus.unfocus();
    _results?.dispose();
    _results = null;
    _clearAggregateResults();
    _debounce?.cancel();
    _suggestion++;
    setState(() {
      _submitted = query;
      _aggregateQuery = query;
      _suggestions = const [];
    });
    // 片源锁开启时强制普通站源，避免此前保存的 18+ 偏好继续生效。
    final adult = widget.store.aggregateAdult && !widget.store.adultLocked;
    for (final site in widget.store.sources) {
      // 聚合 18+ 开关：关只搜普通站源，开只搜 18+ 站源。
      if (site.adult != adult) continue;
      final result = _AggregateSiteResult(site);
      result.feed = DramaFeed(
        load: (page, force) async {
          if (page > 1) return CatalogPage(const []);
          return _repository.catalog(
            site.id,
            query: query,
            page: 1,
            force: force,
          );
        },
      );
      result.feed.addListener(() => _onAggregateFeedChanged(result));
      _aggregateResults.add(result);
    }
    for (final result in _aggregateResults) {
      _aggregatePool.add(result);
    }
  }

  void _onAggregateFeedChanged(_AggregateSiteResult result) {
    if (!mounted) return;
    final feed = result.feed;
    if (result.loading != feed.loading || result.error != feed.error) {
      setState(() {
        result.loading = feed.loading;
        result.error = feed.error;
      });
    }
  }

  /// 列表底部留白：电视为 27；手机与平板竖屏要避开底部悬浮停靠栏，
  /// 否则最后一块结果会被胶囊栏 / 搜索圆钮盖住、点不到。
  double _bottomClearance(BuildContext context, bool television) {
    if (television) return 27;
    final dock = shellDockInset(context);
    return dock > 0 ? dock + 12 : 16;
  }

  void _open(Drama drama) =>
      unawaited(openDrama(context, store: widget.store, drama: drama));

  @override
  Widget build(BuildContext context) {
    final form = AppScope.formFactorOf(context);
    final television = form == FormFactor.television;
    final inset = switch (form) {
      FormFactor.phone => 16.0,
      FormFactor.pad || FormFactor.window => 24.0,
      FormFactor.television => televisionInset,
    };
    return Scaffold(
      // 键盘避让交给外层 AppShell 处理，保证底部菜单随键盘上升。
      resizeToAvoidBottomInset: false,
      body: SafeArea(
        bottom: false,
        child: Column(
          children: [
            _header(),
            _aggregateSwitch(),
            if (!widget.store.aggregateSearch) _sources(),
            Expanded(
              child: ListenableBuilder(
                listenable: Listenable.merge([_explore!, widget.store]),
                builder: (context, _) => _body(context, inset, television),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _header() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 8, 4, 4),
      child: Row(
        children: [
          Expanded(
            child: SearchField(
              hint: '搜索短剧 / 演员',
              controller: _controller,
              focusNode: _focus,
              onChanged: _changed,
              onSubmitted: _submit,
            ),
          ),
          // 点击清除搜索框内的文字；没有文字时才返回首页。
          TextButton(
            onPressed: () {
              if (_controller.text.isNotEmpty) {
                _controller.clear();
                _debounce?.cancel();
                _suggestion++;
                setState(() => _suggestions = const []);
                _focus.requestFocus();
              } else {
                widget.onCancel?.call();
              }
            },
            child: const Text('取消'),
          ),
        ],
      ),
    );
  }

  /// 聚合搜索开关卡片：一次搜索所有站点和片源。
  Widget _aggregateSwitch() {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final enabled = widget.store.aggregateSearch;
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 2, 12, 6),
      child: Material(
        color: colors.surfaceContainerLow,
        borderRadius: BorderRadius.circular(14),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: () => _toggleAggregate(!enabled),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        enabled
                            ? (widget.store.aggregateAdult &&
                                  !widget.store.adultLocked
                                  ? '聚合搜索 · 仅 18+'
                                  : '聚合搜索 · 普通资源')
                            : '聚合搜索',
                        style: theme.textTheme.titleMedium?.copyWith(
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        '同时搜所有站点和片源',
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: colors.onSurfaceVariant,
                        ),
                      ),
                      // 隐藏片源锁开启时隐藏 18+ 开关（已锁定就不提供 18+ 聚合）。
                      if (enabled && !widget.store.adultLocked)
                        Padding(
                          padding: const EdgeInsets.only(top: 8),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              SizedBox(
                                height: 20,
                                child: Switch(
                                  value: widget.store.aggregateAdult,
                                  onChanged: _toggleAggregateAdult,
                                ),
                              ),
                              const SizedBox(width: 6),
                              Text(
                                '18+ 聚合搜索',
                                style: theme.textTheme.bodySmall?.copyWith(
                                  color: colors.onSurfaceVariant,
                                ),
                              ),
                            ],
                          ),
                        ),
                    ],
                  ),
                ),
                Switch(value: enabled, onChanged: _toggleAggregate),
              ],
            ),
          ),
        ),
      ),
    );
  }

  void _toggleAggregateAdult(bool value) {
    // 先写入偏好再重搜：_runAggregateSearch 会读 aggregateAdult 决定站源范围。
    unawaited(
      widget.store.setAggregateAdult(value).then((_) {
        if (!mounted) return;
        _clearAggregateResults();
        final query = _aggregateQuery.isNotEmpty ? _aggregateQuery : _submitted;
        if (query.isNotEmpty) _runAggregateSearch(query);
        setState(() {});
      }),
    );
    setState(() {});
  }

  void _toggleAggregate(bool value) {
    unawaited(widget.store.setAggregateSearch(value));
    if (value) {
      // 切到聚合：清掉当前标签内的单站结果，避免与新模式的分组结果混淆。
      _results?.dispose();
      _results = null;
      _clearAggregateResults();
      _submitted = '';
      _controller.clear();
    } else if (_submitted.isNotEmpty) {
      // 切回单站：用已提交的关键词恢复本标签内的单站搜索。
      _runSearch(_submitted);
    } else {
      _clearAggregateResults();
    }
    setState(() {});
  }

  Widget _sources() {
    final sources = widget.store.sources;
    if (sources.length < 2) return const SizedBox(height: 4);
    return SizedBox(
      height: 42,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.fromLTRB(12, 4, 12, 4),
        itemCount: sources.length,
        separatorBuilder: (_, _) => const SizedBox(width: 8),
        itemBuilder: (context, index) {
          final site = sources[index];
          final selected = site.id == widget.store.source;
          return ChoiceChip(
            label: Text(
              site.name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
            selected: selected,
            showCheckmark: false,
            visualDensity: VisualDensity.compact,
            onSelected: (_) {
              if (site.id != widget.store.source) {
                unawaited(
                  widget.store
                      .setSource(site.id)
                      .then((_) {
                        if (!mounted) return;
                        // 搜索后切换资源：视为在新资源里搜索同一个目标。
                        // setSource 完成后 store.source 已是新资源，_runSearch 会用它重建目录。
                        if (_submitted.isNotEmpty) {
                          _runSearch(_submitted);
                        } else if (_controller.text.trim().isNotEmpty) {
                          // 正在输入：按新站源重新取联想词。
                          _changed(_controller.text);
                        }
                        unawaited(_loadHot());
                      })
                      .catchError((Object _) {}),
                );
              }
            },
          );
        },
      ),
    );
  }

  Widget _body(BuildContext context, double inset, bool television) {
    // 正在输入且尚未提交时优先显示联想词。
    if (_suggestions.isNotEmpty && _controller.text.trim() != _submitted) {
      return _suggestionsBody(context, inset, television);
    }
    if (_aggregateQuery.isNotEmpty) {
      return _aggregateBody(context, inset, television);
    }
    final results = _results;
    if (results != null) return _resultsBody(context, inset, television);
    return _homeFeed(context, inset, television);
  }

  Widget _homeFeed(BuildContext context, double inset, bool television) {
    final explore = _explore!;
    final source = explore.source;
    final discovery = _discoverySlivers(context, inset);
    if (source == null) {
      return CustomScrollView(
        slivers: [
          ...discovery,
          const SliverFillRemaining(
            hasScrollBody: false,
            child: StatusView(
              title: '暂无可用站源',
              message: '请在 我的 › 模块 中开启站源',
              icon: Icons.public_off_rounded,
            ),
          ),
        ],
      );
    }
    final feed = explore.feed!;
    final items = feed.items;
    // 红果推荐榜（AI 剧榜）：前 3 名放大卡片，其余两列紧凑列表。
    if (explore.recommending) {
      return _rankingBody(context, feed, items, inset, television, discovery);
    }
    return LayoutBuilder(
      builder: (context, constraints) => AutoLoadMore(
        feed: feed,
        child: CustomScrollView(
          slivers: [
            // 最近搜索、大家都在搜放在最上方，进入搜索页即可见。
            ...discovery,
            if (items.isEmpty)
              SliverFillRemaining(
                hasScrollBody: false,
                child: _feedStatus(feed, inset),
              )
            else ...[
              SliverPadding(
                padding: EdgeInsets.fromLTRB(inset, 16, inset, 0),
                sliver: DramaSliverGrid(
                  width: constraints.maxWidth - inset * 2,
                  items: items,
                  rankOf: (drama) => explore.rankIn(explore.tab, drama),
                  heroScope: 'drama',
                  showScore: explore.tab.id != recommendTab.id,
                  exploreBlur: true,
                  onOpen: _open,
                  onMore: (drama) => quickFollow(context, widget.store, drama),
                ),
              ),
              SliverPadding(
                padding: EdgeInsets.fromLTRB(inset, 8, inset, 0),
                sliver: SliverToBoxAdapter(child: FeedFooter(feed: feed)),
              ),
            ],
            SliverPadding(
              padding: EdgeInsets.only(
                bottom: _bottomClearance(context, television),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _feedStatus(DramaFeed feed, double inset) {
    if (feed.loading) {
      return DramaGridSkeleton(
        key: const ValueKey('loading'),
        padding: EdgeInsets.fromLTRB(inset, 16, inset, 0),
      );
    }
    if (feed.error.isNotEmpty) {
      return StatusView(
        key: const ValueKey('error'),
        title: '暂时无法加载',
        message: feed.error,
        icon: Icons.cloud_off_rounded,
        action: '重试',
        onAction: () => feed.reload(force: true),
      );
    }
    return StatusView(
      key: const ValueKey('empty'),
      title: '这里还没有剧',
      message: '换一个站源看看',
      icon: Icons.inbox_outlined,
      action: '刷新',
      onAction: () => feed.reload(force: true),
    );
  }

  List<Widget> _discoverySlivers(BuildContext context, double inset) {
    final recent = widget.store.recentSearches;
    final hot = _hot;
    if (recent.isEmpty && hot.isEmpty) return const [];
    return [
      SliverPadding(
        padding: EdgeInsets.fromLTRB(inset, 12, inset, 0),
        sliver: SliverToBoxAdapter(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (recent.isNotEmpty) ...[
                _RecentSearchesSection(
                  recent: recent,
                  onSearch: _submit,
                  onClear: () => widget.store.clearRecentSearches().catchError(
                    (Object _) {},
                  ),
                ),
                if (hot.isNotEmpty) const SizedBox(height: 20),
              ],
              if (hot.isNotEmpty)
                _HotSearchesSection(items: hot, onSearch: _submit),
            ],
          ),
        ),
      ),
    ];
  }

  Widget _rankingBody(
    BuildContext context,
    DramaFeed feed,
    List<Drama> items,
    double inset,
    bool television,
    List<Widget> discovery,
  ) {
    final topThree = items.take(3).toList();
    final rest = items.skip(3).toList();
    final rankOf = {
      for (final (index, drama) in items.indexed) drama.id: index + 1,
    };
    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth - inset * 2;
        return AutoLoadMore(
          feed: feed,
          child: CustomScrollView(
            slivers: [
              ...discovery,
              SliverPadding(
                padding: EdgeInsets.fromLTRB(inset, 16, inset, 0),
                sliver: SliverToBoxAdapter(
                  child: _TopThreeRow(
                    items: topThree,
                    width: width,
                    onOpen: _open,
                  ),
                ),
              ),
              if (rest.isNotEmpty)
                SliverPadding(
                  padding: EdgeInsets.fromLTRB(inset, 16, inset, 0),
                  sliver: SliverGrid(
                    gridDelegate:
                        const SliverGridDelegateWithFixedCrossAxisCount(
                          crossAxisCount: 2,
                          crossAxisSpacing: 12,
                          mainAxisSpacing: 12,
                          mainAxisExtent: 96,
                        ),
                    delegate: SliverChildBuilderDelegate((context, index) {
                      final drama = rest[index];
                      return _RankListItem(
                        drama: drama,
                        rank: rankOf[drama.id] ?? index + 4,
                        onOpen: _open,
                      );
                    }, childCount: rest.length),
                  ),
                ),
              SliverPadding(
                padding: EdgeInsets.fromLTRB(inset, 8, inset, 0),
                sliver: SliverToBoxAdapter(child: FeedFooter(feed: feed)),
              ),
              SliverPadding(
                padding: EdgeInsets.only(
                  bottom: _bottomClearance(context, television),
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _resultsBody(BuildContext context, double inset, bool television) {
    final results = _results!;
    if (results.items.isEmpty) {
      if (results.loading) {
        return StatusView.loading(key: ValueKey('loading'), title: '正在搜索');
      }
      if (results.error.isNotEmpty) {
        return StatusView(
          key: const ValueKey('error'),
          title: '搜索失败',
          message: results.error,
          icon: Icons.cloud_off_rounded,
          action: '重试',
          onAction: () => results.reload(),
        );
      }
      return StatusView(
        key: const ValueKey('empty'),
        title: '没有找到「$_submitted」',
        message: '换个关键词试试',
        icon: Icons.search_off_rounded,
      );
    }
    return LayoutBuilder(
      key: ValueKey(('results', _submitted)),
      builder: (context, constraints) => AutoLoadMore(
        feed: results,
        child: CustomScrollView(
          slivers: [
            SliverPadding(
              padding: EdgeInsets.fromLTRB(inset, 16, inset, 0),
              sliver: DramaSliverGrid(
                width: constraints.maxWidth - inset * 2,
                items: results.items,
                heroScope: 'drama',
                onOpen: _open,
                onMore: (drama) => quickFollow(context, widget.store, drama),
              ),
            ),
            SliverPadding(
              padding: EdgeInsets.fromLTRB(
                inset,
                8,
                inset,
                _bottomClearance(context, television),
              ),
              sliver: SliverToBoxAdapter(child: FeedFooter(feed: results)),
            ),
          ],
        ),
      ),
    );
  }

  /// 聚合结果：按站点分组，状态 + 横滑结果 + 更多/收起，全部在当前页内完成。
  Widget _aggregateBody(BuildContext context, double inset, bool television) {
    final colors = Theme.of(context).colorScheme;
    return ListView.separated(
      padding: EdgeInsets.fromLTRB(
        0,
        8,
        0,
        _bottomClearance(context, television),
      ),
      itemCount: _aggregateResults.length,
      separatorBuilder: (_, _) => const Divider(height: 1, indent: 16),
      itemBuilder: (context, index) =>
          _aggregateSiteBlock(_aggregateResults[index], colors, inset),
    );
  }

  Widget _aggregateSiteBlock(
    _AggregateSiteResult result,
    ColorScheme colors,
    double inset,
  ) {
    final items = result.feed.items;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 12, 8),
          child: Row(
            children: [
              Container(
                width: 8,
                height: 8,
                decoration: BoxDecoration(
                  color: colors.primary,
                  shape: BoxShape.circle,
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  result.site.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              if (items.isNotEmpty)
                TextButton(
                  onPressed: () => setState(() {
                    result.expanded = !result.expanded;
                  }),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(result.expanded ? '收起' : '更多'),
                      Icon(
                        result.expanded
                            ? Icons.expand_less
                            : Icons.chevron_right,
                        size: 18,
                      ),
                    ],
                  ),
                ),
            ],
          ),
        ),
        if (result.loading && items.isEmpty)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 18),
            child: Center(child: CircularProgressIndicator()),
          )
        else if (result.error.isNotEmpty && items.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 16),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    result.error,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 13,
                      color: colors.onSurfaceVariant,
                    ),
                  ),
                ),
                TextButton(
                  onPressed: () => _aggregatePool.add(result),
                  child: const Text('重试'),
                ),
              ],
            ),
          )
        else if (items.isEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(32, 4, 16, 12),
            child: Text(
              '没有结果',
              style: TextStyle(fontSize: 13, color: colors.onSurfaceVariant),
            ),
          )
        else if (result.expanded)
          Padding(
            padding: EdgeInsets.fromLTRB(inset, 0, inset, 8),
            child: Wrap(
              spacing: 10,
              runSpacing: 14,
              children: [
                for (final drama in items)
                  SizedBox(
                    width: 108,
                    child: DramaTile(
                      drama: drama,
                      onTap: () => _open(drama),
                      onMore: () => quickFollow(context, widget.store, drama),
                    ),
                  ),
              ],
            ),
          )
        else
          SizedBox(
            height: 176,
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
              itemCount: items.length,
              separatorBuilder: (_, _) => const SizedBox(width: 10),
              itemBuilder: (context, index) {
                final drama = items[index];
                return SizedBox(
                  width: 108,
                  child: DramaTile(
                    drama: drama,
                    onTap: () => _open(drama),
                    onMore: () => quickFollow(context, widget.store, drama),
                  ),
                );
              },
            ),
          ),
      ],
    );
  }
}

/// 聚合搜索里单个站点的结果状态：加载中 / 错误 / 成功，以及是否展开看更多。
class _AggregateSiteResult {
  _AggregateSiteResult(this.site);
  final SourceSite site;
  late final DramaFeed feed;
  bool loading = true;
  String error = '';
  bool expanded = false;

  void dispose() => feed.dispose();
}

const _heatColor = Color(0xFFFF5A5F);

class _TopThreeRow extends StatelessWidget {
  const _TopThreeRow({
    required this.items,
    required this.width,
    required this.onOpen,
  });
  final List<Drama> items;
  final double width;
  final ValueChanged<Drama> onOpen;

  @override
  Widget build(BuildContext context) {
    const gap = 10.0;
    final cardWidth = (width - gap * 2) / 3;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (final (index, drama) in items.indexed) ...[
          if (index > 0) const SizedBox(width: gap),
          SizedBox(
            width: cardWidth,
            child: _TopThreeCard(drama: drama, rank: index + 1, onOpen: onOpen),
          ),
        ],
      ],
    );
  }
}

class _TopThreeCard extends StatelessWidget {
  const _TopThreeCard({
    required this.drama,
    required this.rank,
    required this.onOpen,
  });
  final Drama drama;
  final int rank;
  final ValueChanged<Drama> onOpen;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return InkWell(
      onTap: () => onOpen(drama),
      borderRadius: BorderRadius.circular(12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          AspectRatio(
            aspectRatio: 2 / 3,
            child: Stack(
              fit: StackFit.expand,
              children: [
                ClipRRect(
                  borderRadius: BorderRadius.circular(12),
                  child: DramaCover(drama: drama, radius: 12),
                ),
                IgnorePointer(
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(12),
                      gradient: LinearGradient(
                        begin: Alignment.topCenter,
                        end: Alignment.bottomCenter,
                        stops: const [.5, 1],
                        colors: [
                          Colors.transparent,
                          Colors.black.withValues(alpha: .7),
                        ],
                      ),
                    ),
                  ),
                ),
                Positioned(left: 0, top: 0, child: RankBadge(rank: rank)),
              ],
            ),
          ),
          const SizedBox(height: 8),
          Text(
            drama.title,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
              fontSize: 14,
              fontWeight: FontWeight.w600,
              height: 1.25,
            ),
          ),
          const SizedBox(height: 3),
          Text(
            _metric(drama),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: 11, color: colors.onSurfaceVariant),
          ),
        ],
      ),
    );
  }

  static String _metric(Drama drama) {
    final parts = [
      if (drama.episodes > 0) '${drama.episodes}集',
      if (drama.heat.isNotEmpty) drama.heat,
    ];
    return parts.join(' · ');
  }
}

class _RankListItem extends StatelessWidget {
  const _RankListItem({
    required this.drama,
    required this.rank,
    required this.onOpen,
  });
  final Drama drama;
  final int rank;
  final ValueChanged<Drama> onOpen;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return InkWell(
      onTap: () => onOpen(drama),
      borderRadius: BorderRadius.circular(10),
      child: Row(
        children: [
          SizedBox(
            width: 62,
            height: 88,
            child: Stack(
              fit: StackFit.expand,
              children: [
                ClipRRect(
                  borderRadius: BorderRadius.circular(8),
                  child: DramaCover(drama: drama, radius: 8, details: false),
                ),
                Positioned(
                  left: 0,
                  top: 0,
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 2,
                    ),
                    decoration: BoxDecoration(
                      color: Colors.black.withValues(alpha: .62),
                      borderRadius: const BorderRadius.only(
                        topLeft: Radius.circular(8),
                        bottomRight: Radius.circular(6),
                      ),
                    ),
                    child: Text(
                      '$rank',
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 11,
                        fontWeight: FontWeight.w800,
                        height: 1.2,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Text(
                  drama.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w600,
                    height: 1.3,
                  ),
                ),
                const SizedBox(height: 6),
                Text.rich(
                  TextSpan(
                    children: [
                      if (drama.heat.isNotEmpty)
                        TextSpan(
                          text: drama.heat,
                          style: const TextStyle(
                            color: _heatColor,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      if (drama.heat.isNotEmpty && drama.episodes > 0)
                        const TextSpan(text: ' · '),
                      if (drama.episodes > 0)
                        TextSpan(
                          text: '${drama.episodes}集',
                          style: TextStyle(color: colors.onSurfaceVariant),
                        ),
                    ],
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 12, height: 1.3),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _RecentSearchesSection extends StatelessWidget {
  const _RecentSearchesSection({
    required this.recent,
    required this.onSearch,
    required this.onClear,
  });
  final List<String> recent;
  final ValueChanged<String> onSearch;
  final VoidCallback onClear;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            const Expanded(
              child: Text(
                '最近搜索',
                style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
              ),
            ),
            IconButton(
              tooltip: '清空',
              onPressed: onClear,
              icon: const Icon(Icons.delete_outline_rounded, size: 20),
            ),
          ],
        ),
        const SizedBox(height: 2),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            for (final query in recent)
              ActionChip(
                avatar: const Icon(Icons.history_rounded, size: 16),
                label: Text(query),
                onPressed: () => onSearch(query),
              ),
          ],
        ),
      ],
    );
  }
}

class _HotSearchesSection extends StatelessWidget {
  const _HotSearchesSection({required this.items, required this.onSearch});
  final List<RankingItem> items;
  final ValueChanged<String> onSearch;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Text(
          '大家都在搜',
          style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
        ),
        const SizedBox(height: 4),
        for (final item in items)
          InkWell(
            onTap: () => onSearch(item.drama.title),
            borderRadius: BorderRadius.circular(8),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: Row(
                children: [
                  SizedBox(
                    width: 22,
                    child: Text(
                      '${item.rank}',
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w800,
                        color: item.rank <= 3
                            ? _heatColor
                            : colors.onSurfaceVariant,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      item.drama.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  const SizedBox(width: 12),
                  if (item.metric.isNotEmpty)
                    Text(
                      item.metric,
                      style: TextStyle(
                        fontSize: 12,
                        color: colors.onSurfaceVariant,
                      ),
                    )
                  else if (item.drama.heat.isNotEmpty)
                    Text(
                      item.drama.heat,
                      style: TextStyle(
                        fontSize: 12,
                        color: colors.onSurfaceVariant,
                      ),
                    ),
                ],
              ),
            ),
          ),
      ],
    );
  }
}
