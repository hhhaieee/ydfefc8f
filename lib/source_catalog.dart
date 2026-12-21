import 'core_bridge.dart';
import 'models.dart';
import 'ranking_models.dart';

/// 把标签文本规范化成可与分类名比较的形式：去空白、去 `tag:` 前缀、统一大小写。
/// 详情页标签（如「奇幻」「奇幻脑洞」）用它去匹配站源分类频道名。
String normalizeCategoryName(String name) {
  var text = name.trim();
  if (text.startsWith(SourceCatalog.topicPrefix)) {
    text = text.substring(SourceCatalog.topicPrefix.length);
  }
  return text.replaceAll(RegExp(r'\s+'), '').toLowerCase();
}

/// 在给定分类里按规范化名称找第一个匹配项；找不到返回 null。
/// 先精确匹配，再退化为「分类名包含标签」或「标签包含分类名」，以覆盖
/// 「奇幻脑洞」这类标签对「奇幻」频道的模糊命中。
CatalogCategory? findCategoryByTag(
  Iterable<CatalogCategory> categories,
  String tag,
) {
  final needle = normalizeCategoryName(tag);
  if (needle.isEmpty) return null;
  for (final category in categories) {
    if (normalizeCategoryName(category.name) == needle) return category;
  }
  for (final category in categories) {
    final name = normalizeCategoryName(category.name);
    if (name.isNotEmpty && (name.contains(needle) || needle.contains(name))) {
      return category;
    }
  }
  return null;
}

String categoryName(String name) {
  final compact = name.trim().replaceAll(RegExp(r'\s+'), '');
  return switch (compact) {
    'AI成人短剧' || 'AI短剧' => 'AI 短剧',
    'AI成人漫剧' || 'AI漫剧' => 'AI 漫剧',
    'AI换脸' => 'AI 换脸',
    'AI魔改' => 'AI 魔改',
    'AI剧' => 'AI 剧',
    '' => '未分类',
    _ => name.trim(),
  };
}

class SourceCatalog {
  SourceCatalog(this.repository, this.source);
  final AppRepository repository;
  final SourceSite source;
  List<CatalogCategory> _remote = const [];
  List<RankingBoard> _boards = const [];
  final _library = <String, Drama>{};

  /// 推荐沉浸刷剧使用的 genre。红果模块 1.3.1 内置两条动态 feed：
  /// - home_feed：首页无限刷流（tabType 16 + bottomTab 7），池子最大、每次
  ///   cell/change 换一批，最接近官方 App 首页推荐，随机感最强；
  /// - find_drama：找剧页刷流（tabType 8），池子相对固定。
  /// 用 home_feed 让推荐页走首页无限流，从根上扩大内容池、减少"刷来刷去
  /// 都是那些"。换 key 后 core 的推荐缓存 key（source|recommendation:genre）
  /// 随之改变，旧缓存不再命中，首次会拉取新流。
  static const recommendGenre = 'home_feed';
  static const topicPrefix = 'tag:';

  bool get recommends => source.recommends;

  List<RankingBoard> get boards => _boards;

  List<CatalogCategory> get categories {
    final names = <String>{};
    final remote = [
      for (final category in _remote)
        if (category.id.isNotEmpty && names.add(categoryName(category.name)))
          CatalogCategory(category.id, categoryName(category.name)),
    ];
    final topics = remote.any(
      (category) => category.id.startsWith(topicPrefix),
    );
    final local = topics
        ? const <String>[]
        : ({
            for (final drama in _library.values) categoryName(drama.category),
          }.where(names.add).toList()..sort());
    return [
      CatalogCategory.all,
      ...remote,
      for (final name in local)
        CatalogCategory('local:$name', name, local: true),
    ];
  }

  Future<void> loadCategories({bool force = false}) async {
    try {
      remember((await repository.cached(source.id)).items);
    } catch (_) {}
    try {
      _boards = [
        for (final board in await repository.rankingBoards())
          if (board.source == source.id) board,
      ];
    } catch (_) {}
    _remote = await repository.categories(source.id, force: force);
  }

  Future<RankingPage> ranking(
    RankingBoard board, {
    int page = 1,
    bool force = false,
  }) => repository.rankings(board, page: page, force: force);

  void remember(Iterable<Drama> items) {
    for (final drama in items) {
      if (drama.source != source.id) continue;
      _library[drama.id] = _library[drama.id]?.merge(drama) ?? drama;
    }
  }

  Future<CatalogPage> cached(CatalogCategory category) async => _within(
    category,
    await repository.cached(source.id, category: _request(category)),
  );

  Future<CatalogPage> fetch(
    CatalogCategory category, {
    int page = 1,
    String lane = '',
    bool force = false,
  }) async {
    final result = await repository.catalog(
      source.id,
      category: _request(category),
      page: page,
      lane: lane,
      force: force,
    );
    return _within(category, result);
  }

  Future<CatalogPage> recommendations({
    bool more = false,
    bool force = false,
  }) => repository.recommendations(
    source.id,
    recommendGenre,
    more: more,
    force: force,
  );

  Future<CatalogPage> search(String query, {int page = 1}) async {
    final result = await repository.catalog(
      source.id,
      query: query,
      page: page,
    );
    return CatalogPage(
      result.items,
      hasMore: source.pagedSearch && result.hasMore,
      warning: result.warning,
      page: result.page,
      fresh: result.fresh,
    );
  }

  String _request(CatalogCategory category) =>
      category.local ? '' : category.id;

  CatalogPage _within(CatalogCategory category, CatalogPage page) {
    remember(page.items);
    if (!category.local) return page;
    return CatalogPage(
      [
        for (final drama in _library.values)
          if (categoryName(drama.category) == category.name) drama,
      ],
      hasMore: page.hasMore,
      warning: page.warning,
      page: page.page,
      fresh: page.fresh,
    );
  }
}
