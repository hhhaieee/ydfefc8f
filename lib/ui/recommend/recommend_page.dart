import 'dart:async';
import 'dart:math';

import 'package:flutter/material.dart';

import '../../app_language.dart';
import '../../core_bridge.dart';
import '../../local_store.dart';
import '../../models.dart';
import '../../source_catalog.dart';
import '../app_scope.dart';
import '../modules/modules_page.dart';
import '../player/playback_handle.dart';
import '../player/playback_page.dart';
import '../shell/app_shell.dart';
import '../widgets/choice_panel.dart';

/// 推荐页是否处于可见 tab。切到首页/找剧/搜索等其它 tab 时应释放播放器，
/// 避免刷剧音频在后台继续播放（IndexedStack 会保活页面，不会自动 dispose）。
final ValueNotifier<bool> recommendActive = ValueNotifier<bool>(true);

/// 推荐沉浸刷剧的预热缓存，分两层：
/// - 完整预热 [_cache]：详情/季列表/首集播放计划，由「预开下一剧」在开始刷剧后驱动，
///   也由 B1「深」档在首屏就绪时提前驱动（含 preload）；
/// - 轻量元数据 [_metaCache]：仅详情/季列表，由 B1「浅/中」档在首屏就绪时驱动；
///   「中」档还会把 resolve 出的首集播放计划写入 [_cache]（不拉流）。
/// B1 强度（浅/中/深）只决定预热到哪一步，且仅在本文件（推荐流）内使用，
/// 与「预开下一集」「长视频预缓冲」两个全局开关完全解耦——改强度不会动那两个开关，
/// 即使它们都关闭，B1 仍按所选强度提前备好前几部。常规点播不受影响。
class _FeedNextWarmer {
  _FeedNextWarmer(this._repo);

  final AppRepository _repo;
  /// 完整预热（含播放计划），开始刷剧后才由 _warmAhead 驱动。
  final Map<String, _WarmedDrama> _cache = {};
  /// B1 轻量元数据（详情/季列表，无播放计划、不缓冲视频、不建会话）。
  final Map<String, _WarmedDrama> _metaCache = {};

  Iterable<String> get ids => _cache.keys;

  /// 读取某剧已预热到的真实集数（完整缓存或 B1 元数据缓存），没有则返回 0。
  /// 用于判断「当前剧是否只有一集」以决定往后多预热几部剧。
  int episodeCountOf(String id) {
    final full = _cache[id]?.detail?.episodes.length;
    if (full != null) return full;
    return _metaCache[id]?.detail?.episodes.length ?? 0;
  }

  /// B1：只缓存一部剧的详情与季列表，不解析首集 URL、不创建 native 会话。
  /// 与「预开下一集」「长视频预缓冲」两个全局开关完全解耦。
  void warmMeta(Drama drama) {
    if (drama.id.isEmpty ||
        _metaCache.containsKey(drama.id) ||
        _cache.containsKey(drama.id)) {
      return;
    }
    final entry = _WarmedDrama(drama.id);
    _metaCache[drama.id] = entry;
    unawaited(() async {
      try {
        // detail 与 seasons 互不依赖，并发拉取省一次网络往返。
        final results = await Future.wait([
          _repo.detail(drama),
          _repo.seasons(drama).catchError((Object _) => <DramaSeason>[]),
        ]);
        if (!identical(_metaCache[drama.id], entry)) return;
        final detail = results[0] as DramaDetail;
        final seasons = results[1] as List<DramaSeason>;
        entry.detail = detail;
        entry.seasons = seasons;
        entry.startIndex = recommendStartIndex(drama.id, detail.episodes.length);
      } catch (_) {
        // 元数据预热失败不影响播放：滑到该剧时 _ensure 会走常规加载。
      }
    }());
  }

  /// 预热一部剧（完整：复用 B1 元数据 + 首集播放计划）。
  /// 已预热/正在预热则跳过；任一环节失败都会安全释放已取得的计划。
  void warm(Drama drama, {required int quality}) {
    if (drama.id.isEmpty || _cache.containsKey(drama.id)) return;
    final entry = _WarmedDrama(drama.id);
    _cache[drama.id] = entry;
    // 消费 B1 已备好的元数据，省掉 detail/seasons 两次网络往返。
    final meta = _metaCache.remove(drama.id);
    final repo = _repo;
    unawaited(() async {
      try {
        final detail = meta?.detail ?? await repo.detail(drama);
        // 已被移出缓存（滑走/换源/释放）→ 不再继续，避免浪费与悬挂计划。
        if (!identical(_cache[drama.id], entry) || detail.episodes.isEmpty) {
          return;
        }
        final seasons = meta?.seasons ?? await repo
            .seasons(drama)
            .catchError((Object _) => <DramaSeason>[]);
        if (!identical(_cache[drama.id], entry)) return;
        // 起始集按 id 确定性随机（前 6 集），预热与实际播放必须命中同一集，
        // 否则 seedPlan 会与 index 对不上而播错。把 index 随预热结果一起缓存，
        // 避免「播放时再算一次」因 id/集数口径不同而对不上。
        final start = recommendStartIndex(drama.id, detail.episodes.length);
        entry.startIndex = start;
        // preload 走 core 的 prebufferMB 注入：长视频/短剧的预缓冲「同理」生效。
        final plan = await repo.preload(
          drama,
          detail.episodes[start],
          quality: quality,
        );
        final stillWanted = identical(_cache[drama.id], entry);
        if (!stillWanted || plan == null || plan.url.isEmpty) {
          if (plan != null) {
            unawaited(repo.release(plan.session).catchError((Object _) {}));
          }
          return;
        }
        entry.detail = detail;
        entry.seasons = seasons;
        entry.plan = plan;
      } catch (_) {
        // 预热失败不影响正常播放：滑到该剧时 _ensure 会走常规加载。
      }
    }());
  }

  /// B1 中档：复用 B1 元数据 + 首集播放计划（resolve，不 preload、不拉流）。
  /// 命中后 take 能把 plan 交给 _ensure 当 seedPlan，省掉一次 resolve 往返；
  /// 与完整预热 warm 的唯一区别是不调用 preload，因此不产生视频预取流量。
  /// 与「预开下一集」「长视频预缓冲」两个全局开关仍完全解耦。
  void warmPlan(Drama drama, {required int quality}) {
    if (drama.id.isEmpty || _cache.containsKey(drama.id)) return;
    final entry = _WarmedDrama(drama.id);
    _cache[drama.id] = entry;
    // 消费 B1 已备好的元数据，省掉 detail/seasons 两次网络往返。
    final meta = _metaCache.remove(drama.id);
    final repo = _repo;
    unawaited(() async {
      try {
        final detail = meta?.detail ?? await repo.detail(drama);
        if (!identical(_cache[drama.id], entry) || detail.episodes.isEmpty) {
          return;
        }
        final seasons = meta?.seasons ?? await repo
            .seasons(drama)
            .catchError((Object _) => <DramaSeason>[]);
        if (!identical(_cache[drama.id], entry)) return;
        // 起始集口径必须与真正播放一致，否则 seedPlan 对不上会播错集。
        final start = recommendStartIndex(drama.id, detail.episodes.length);
        entry.startIndex = start;
        // 只解析播放地址，不 preload：中档不拉视频流。
        final plan = await repo.resolve(
          drama,
          detail.episodes[start],
          quality: quality,
        );
        final stillWanted = identical(_cache[drama.id], entry);
        if (!stillWanted) {
          unawaited(repo.release(plan.session).catchError((Object _) {}));
          return;
        }
        entry.detail = detail;
        entry.seasons = seasons;
        entry.plan = plan;
      } catch (_) {
        // 中档预热失败不影响正常播放：滑到该剧时 _ensure 会走常规 resolve。
      }
    }());
  }

  /// 取出并移交某剧的预热结果：完整预热优先；未命中时用 B1 元数据顶上
  /// （plan 为 null，_ensure 会走常规 resolve，但省掉详情/季列表的往返）。
  _WarmedDrama? take(String id) {
    final full = _cache.remove(id);
    if (full != null) {
      _metaCache.remove(id);
      return full;
    }
    final meta = _metaCache.remove(id);
    // 元数据仍在加载中（detail 为空）则丢弃，让 _ensure 走常规路径自行算起始集。
    return meta != null && meta.detail != null ? meta : null;
  }

  /// 丢弃不再需要的预热项并释放其播放计划。
  void release(String id) {
    final entry = _cache.remove(id);
    final plan = entry?.plan;
    if (plan != null) {
      unawaited(_repo.release(plan.session).catchError((Object _) {}));
    }
    _metaCache.remove(id);
  }

  /// 窗口外的 B1 元数据直接丢弃（无会话需释放）。
  void pruneMeta(Iterable<String> keep) {
    final wanted = keep.toSet();
    for (final id in _metaCache.keys.toList()) {
      if (!wanted.contains(id)) _metaCache.remove(id);
    }
  }

  void clear() {
    for (final id in _cache.keys.toList()) {
      release(id);
    }
    _metaCache.clear();
  }
}

class _WarmedDrama {
  _WarmedDrama(this.id);
  final String id;
  DramaDetail? detail;
  List<DramaSeason> seasons = const [];
  PlaybackPlan? plan;
  /// 预热时选定的起始集，移交播放时直接复用，保证 seedPlan 命中同一集。
  int startIndex = 0;
}

/// 推荐沉浸刷剧的起始集：前 6 集内按 drama.id 确定性挑一集，
/// 但不再是均匀随机——集数越小概率越高，第 1 集概率最高。
/// 总集数不足 6 集时在该剧实际集数范围内按同样规则随机。
///
/// 权重采用线性递减：第 1 集权重 n、第 2 集 n-1 …… 第 n 集 1，
/// 归一化后第 1 集概率约为第 n 集的 n 倍（6 集时约 28.6% → 4.8%）。
///
/// 用 id 哈希而非 Random：同一部剧在「预热」与「真正播放」两处必须算出
/// 同一个 index，否则 seedPlan（预热好的播放计划）会对不上而播错集。
int recommendStartIndex(String dramaId, int episodeCount) {
  if (episodeCount <= 0) return 0;
  const head = 6;
  final n = episodeCount < head ? episodeCount : head;
  var hash = 0;
  for (final unit in dramaId.codeUnits) {
    hash = ((hash << 5) - hash + unit) & 0x7fffffff;
  }
  // 权重和 n+(n-1)+...+1 = n(n+1)/2，把哈希落点压进这个区间，
  // 再按各集权重逐段命中；小 index 权重更大，故概率更高。
  final total = n * (n + 1) ~/ 2;
  var pick = hash % total;
  for (var i = 0; i < n; i++) {
    final weight = n - i;
    if (pick < weight) return i;
    pick -= weight;
  }
  return 0; // 理论不可达，兜底防越界。
}

/// 推荐刷剧往后预热的剧数：单集剧没有「下一集」可预开，省下的能力用来
/// 多预热几部剧（4 部）；其余剧维持 2 部。[episodeCount]<=0（未知）按多集处理。
int recommendWarmAhead(int episodeCount) => episodeCount == 1 ? 4 : 2;

/// 「推荐」标签页：抖音式全屏短剧刷剧流。
/// 上滑换下一部剧、下滑回上一部；每部剧懒加载详情并进入完整播放器，
/// 追剧/选集/全屏/弹幕/详情/设置等能力全部复用现有 [PlaybackPage]。
/// 数据沿用 core 的 recommendations action（按站源各自的推荐 feed；红果走
/// home_feed 首页无限刷流，池子大、随机性强）。
class RecommendPage extends StatefulWidget {
  const RecommendPage({super.key, required this.store});

  final LocalStore store;

  @override
  State<RecommendPage> createState() => _RecommendPageState();
}

class _RecommendPageState extends State<RecommendPage> {
  late final AppRepository _repo = AppScope.of(context).repository;
  late final PageController _pages = PageController();
  late final _FeedNextWarmer _warmer = _FeedNextWarmer(_repo);

  List<SourceSite> _sources = const [];
  String _sourceId = '';
  List<Drama> _items = const [];
  bool _loading = false;
  bool _more = false;
  bool _hasMore = true;
  String? _error;
  int _generation = 0;
  int _current = 0;
  /// 当前剧的真实集数，由 cell 加载 detail 后回报。<=0 表示未知。
  /// 只有一集时本剧没有「下一集」可预加载，用于告知预热器往后多预热几部剧。
  int _currentEpisodes = 0;
  // B1 首次预热的错峰定时器：首屏数据就绪后延迟到首集起播、带宽空闲再预热元数据，
  // 避免与首集 resolve 抢站源请求通道而拖慢起播。换源/刷新/dispose 时取消。
  Timer? _b1Timer;
  // 随机推荐：core 返回的推荐顺序固定，这里在 Dart 层打乱。
  // 每次强制刷新换一个 seed，保证「点刷新」能重新随机，而不是老顺序。
  int _shuffleSeed = 0;
  // 支持的站源（含可切换）。不支持 recommends 的源会用「全部剧」随机填充。
  // 不是 late final：模块排序/卸载、站源开关、隐藏片源解锁后都要同步刷新。
  List<SourceSite> _allSources = const [];
  // 「全部剧」模式的分页游标（catalog 用递增 page，与推荐接口的 more 不同）。
  int _catalogPage = 1;

  /// 实时从 store 读取当前可用站源：已按模块排序排列，且已排除隐藏/锁定/关闭的源。
  List<SourceSite> get _freshSources => [
    for (final site in widget.store.sources)
      if (site.available) site,
  ];

  bool get _currentRecommends {
    if (_sourceId.isEmpty) return false;
    for (final site in _allSources) {
      if (site.id == _sourceId) return site.recommends;
    }
    return false;
  }

  bool _pageActive = true;
  bool _fullscreen = false;

  @override
  void initState() {
    super.initState();
    _pageActive = recommendActive.value;
    _fullscreen = recommendFullscreen.value;
    recommendActive.addListener(_onActiveChanged);
    recommendFullscreen.addListener(_onFullscreenChanged);
    recommendSwitchSource.addListener(_onSwitchSourceRequest);
    recommendAdvanceDrama.addListener(_onAdvanceDrama);
    // 初始 seed 用时间戳，保证每次进推荐页顺序都不同。
    _shuffleSeed = DateTime.now().microsecondsSinceEpoch;
    // 模块排序/卸载、站源开关、隐藏片源解锁都会 notify store，监听后同步刷新选源。
    widget.store.addListener(_onSourcesChanged);
    // 可切换站源：所有可用源都列出；支持 recommends 的走推荐，
    // 不支持的走「全部剧」并随机洗牌。
    _allSources = _freshSources;
    _sources = _allSources;
    if (_sources.isNotEmpty) {
      // 优先恢复上次在刷剧流选的源（仍在可用列表里才恢复），
      // 否则默认优先选中支持推荐的源，再退到第一个可用源。
      final remembered = widget.store.recommendSource;
      SourceSite? restored;
      if (remembered.isNotEmpty) {
        for (final site in _sources) {
          if (site.id == remembered) {
            restored = site;
            break;
          }
        }
      }
      final preferred =
          restored ??
          _sources.firstWhere(
            (s) => s.recommends,
            orElse: () => _sources.first,
          );
      _sourceId = preferred.id;
    }
    unawaited(_load());
  }

  void _onActiveChanged() {
    if (!mounted || _pageActive == recommendActive.value) return;
    setState(() => _pageActive = recommendActive.value);
    if (recommendActive.value) {
      // 切回推荐页：A——补齐「下一剧/再下一剧」的完整预热缓存。离开期间
      // IndexedStack 保活，但预热窗口可能已因换源/滑走被清理；这里用同一个
      // 幂等 _warmAhead 立刻补预热，已缓存的跳过、只补缺失项。其 keep 窗口
      // 包含当前位置往后 2 部，正好保留切出时 B1 预热的元数据不被清掉。
      _warmAhead();
    } else {
      // 切出推荐 tab（去首页/找剧/我的）：B1 立即预热「当前位置往后 2 部」
      // 元数据。此时首集随 active=false 停播、带宽空闲，天然错峰；用户在
      // 其它 tab 逛的这段时间里缓存已备好，切回上滑即可命中。短延迟 400ms
      // 让播放器释放与 setState 完成后再发请求。
      _scheduleB1(const Duration(milliseconds: 400));
    }
  }

  /// store 变化（模块排序/卸载、站源开关、隐藏片源解锁）时刷新选源列表。
  /// 只有站源 id 列表或顺序真的变了才重建，避免无关设置变更触发重载。
  void _onSourcesChanged() {
    if (!mounted) return;
    final fresh = _freshSources;
    final before = _allSources.map((s) => s.id).toList();
    final after = fresh.map((s) => s.id).toList();
    if (before.length == after.length && _sameIds(before, after)) {
      return;
    }
    // 当前源若被卸载/隐藏，回退到记忆源（仍可用）或第一个推荐源/第一个源。
    String next = _sourceId;
    if (!after.contains(next)) {
      final remembered = widget.store.recommendSource;
      SourceSite? fallback;
      if (after.contains(remembered)) {
        fallback = fresh.firstWhere((s) => s.id == remembered);
      }
      fallback ??= fresh.firstWhere(
        (s) => s.recommends,
        orElse: () => fresh.isNotEmpty ? fresh.first : _fallbackSite,
      );
      next = fallback.id;
    }
    final sourceGone = next != _sourceId;
    setState(() {
      _sources = fresh;
      _allSources = fresh;
      _sourceId = next;
      if (sourceGone) {
        _items = const [];
        _hasMore = true;
        _error = null;
        _current = 0;
        _catalogPage = 1;
        _shuffleSeed = DateTime.now().microsecondsSinceEpoch;
      }
    });
    // 必须在 setState 之后写回：setRecommendSource 会同步 notify，
    // 若在此之前调用，_allSources/_sourceId 还是旧值会导致本回调递归。
    if (sourceGone) {
      _resetWarm();
      if (next.isNotEmpty) unawaited(widget.store.setRecommendSource(next));
      unawaited(_load());
    }
  }

  static bool _sameIds(List<String> a, List<String> b) {
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  /// 推荐沉浸刷剧：当前剧播放时预热「下一剧」，滑到它即可直接命中。
  /// 单集剧没有「下一集」可预开，本剧的预开/预缓冲能力闲着，改用于往后多预热
  /// 几部（4 部）；多集剧维持原来的 2 部。只保留当前窗口附近的预热项，
  /// 滑走/换源后释放，避免悬挂 native 播放会话。
  void _warmAhead() {
    if (_items.isEmpty) return;
    final quality = widget.store.playbackPreferences.quality;
    // 判定当前剧是否只有一集：优先用 cell 回报的真实集数，未回报时用预热缓存兜底。
    final episodes = _currentEpisodes > 0
        ? _currentEpisodes
        : _warmer.episodeCountOf(_items[_current].id);
    final ahead = recommendWarmAhead(episodes);
    // 保留窗口包含「当前」：onPageChanged 先于 cell 重建触发，刚滑到的这一部
    // 要等 _ensure 取用，不能在这里被当成过期项释放掉。
    final keep = <String>{
      _items[_current].id,
      for (var delta = 1; delta <= ahead; delta++)
        if (_current + delta < _items.length) _items[_current + delta].id,
    };
    for (final id in _warmer.ids.toList()) {
      if (!keep.contains(id)) _warmer.release(id);
    }
    // B1 轻量元数据同样按窗口清理，避免滑远后堆积。
    _warmer.pruneMeta(keep);
    // 只主动预热「下一部」起的若干部；当前这部由播放器 resolve 或消费已有预热。
    for (var delta = 1; delta <= ahead; delta++) {
      if (_current + delta >= _items.length) break;
      _warmer.warm(_items[_current + delta], quality: quality);
    }
  }

  /// cell 加载完当前剧 detail 后回报真实集数。单集剧若换剧瞬间集数未知、
  /// 按默认 2 部预热过，这里得知是一集后补一次预热窗口。
  void _onCurrentEpisodes(String dramaId, int episodes) {
    if (!mounted || dramaId != _items[_current].id) return;
    final wasSingle = _currentEpisodes == 1;
    _currentEpisodes = episodes;
    if (episodes == 1 && !wasSingle) _warmAhead();
  }

  /// B1（首屏数据就绪即预热前两剧）是否放行，受「我的-代理 → 推荐预热」
  /// 三段开关控制：off=不预热；on=总是预热；auto=仅代理开关打开时预热。
  /// 代理开关判定与「我的-代理」一键开关一致（manual 且填了地址）。
  Future<bool> _b1PreheatAllowed() async {
    switch (widget.store.feedPreheat) {
      case 'on':
        return true;
      case 'auto':
        final settings = await _repo.resourceSettings();
        return settings.proxyMode == 'manual' && settings.proxyUrl.isNotEmpty;
      case 'off':
      default:
        return false;
    }
  }

  /// 错峰调度 B1 元数据预热：[duration] 到点后若页面仍在、且未换源/刷新（generation
  /// 未变）才真正执行。重复调度会取消上一次，避免首屏与切出叠加多次请求。
  void _scheduleB1(Duration duration) {
    _b1Timer?.cancel();
    final generation = _generation;
    _b1Timer = Timer(duration, () {
      _b1Timer = null;
      if (!mounted || generation != _generation) return;
      unawaited(_warmB1Ahead());
    });
  }

  /// B1 预热当前位置往后 2 部剧，深度由「预热强度」决定：
  /// 浅=仅元数据（详情/季列表）；中=元数据+首集播放地址（resolve，不拉流）；
  /// 深=完整预热（含 preload 拉流）。三档都只作用于推荐流 B1，与「预开下一集」
  /// 「长视频预缓冲」两个全局开关无关，也不影响常规点播。
  /// 用「当前位置」而非固定列表头：切出/切回时用户已刷到中段，预热接下来
  /// 会刷到的剧才有意义。各档内部按 id 去重，已热/已完整预热的自动跳过。
  /// 受「推荐预热」三段开关控制。
  Future<void> _warmB1Ahead() async {
    if (!mounted || !await _b1PreheatAllowed() || !mounted) return;
    final depth = widget.store.feedPreheatDepth;
    final quality = widget.store.playbackPreferences.quality;
    for (var delta = 0; delta < 2 && _current + delta < _items.length; delta++) {
      final drama = _items[_current + delta];
      switch (depth) {
        case 'deep':
          _warmer.warm(drama, quality: quality);
        case 'medium':
          _warmer.warmPlan(drama, quality: quality);
        case 'light':
        default:
          _warmer.warmMeta(drama);
      }
    }
  }

  void _resetWarm() {
    _warmer.clear();
    _currentEpisodes = 0;
  }

  static const _fallbackSite = SourceSite('', '', '');

  void _onFullscreenChanged() {
    if (!mounted || _fullscreen == recommendFullscreen.value) return;
    setState(() => _fullscreen = recommendFullscreen.value);
  }

  /// 推荐刷剧「本剧只有一集播完」：上滑换下一部剧，不进全屏。
  /// 只有当前推荐页处于活跃、且未在标准全屏态时才换剧（全屏态有自己的切集）。
  void _onAdvanceDrama() {
    if (!mounted || !_pageActive || _fullscreen || _items.isEmpty) return;
    _step(1);
  }

  /// 播放设置面板「推荐换源」触发：先退出可能的全屏态，再弹出选源面板。
  /// 延迟到帧后执行，确保触发方的设置面板已 pop、context 稳定。
  void _onSwitchSourceRequest() {
    if (!mounted || !recommendActive.value) return;
    recommendFullscreen.value = false;
    // 退出全屏会重建播放器树（PlaybackPage ↔ RecommendPage），面板要等这轮
    // 重建结束、context 稳定后再弹，否则锚点/context 失效导致换源看似无效。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !context.mounted) return;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !context.mounted) return;
        unawaited(_pickSource());
      });
    });
  }

  @override
  void dispose() {
    _generation++;
    _b1Timer?.cancel();
    recommendActive.removeListener(_onActiveChanged);
    recommendFullscreen.removeListener(_onFullscreenChanged);
    recommendSwitchSource.removeListener(_onSwitchSourceRequest);
    recommendAdvanceDrama.removeListener(_onAdvanceDrama);
    widget.store.removeListener(_onSourcesChanged);
    _resetWarm();
    _pages.dispose();
    super.dispose();
  }

  /// `context canceled` 是切 tab / 换源 / 冷启动并发时 active 请求被主动取消
  /// 的内部信号，不是真实的加载失败。native 侧自身超时取消时 generation 未必
  /// 变化，直接 error.toString() 会把英文原文显示成「context canceled」并卡住，
  /// 必须手动点重试。这里静默重试一次：重试拿到新的 generation 与请求序号，
  /// 不会再撞上 native 的陈旧请求保护。与 drama_feed.dart 的处理保持一致。
  static const _cancelRetries = 1;
  static bool _isCancellation(Object error) {
    final text = error.toString().toLowerCase();
    return text.contains('context canceled') ||
        text.contains('context cancelled');
  }

  Future<void> _load({
    bool more = false,
    bool force = false,
    int retries = 0,
    bool skipGuard = false,
  }) async {
    if (_sourceId.isEmpty) return;
    // 静默重试时 loading/more 尚未复位，跳过 guard 避免重试被自己挡掉。
    if (more && !skipGuard && (_loading || _more || !_hasMore)) return;
    final generation = ++_generation;
    setState(() {
      _loading = !more;
      _more = more;
      _error = null;
    });
    try {
      // 强制刷新时换 seed，让同一批剧也能洗出不同顺序。
      if (force) _shuffleSeed = DateTime.now().microsecondsSinceEpoch;
      // 支持推荐接口用 recommendations；不支持的源用「全部剧」随机填充。
      final CatalogPage page;
      if (_currentRecommends) {
        page = await _repo.recommendations(
          _sourceId,
          SourceCatalog.recommendGenre,
          more: more,
          force: force,
        );
      } else {
        if (!more) _catalogPage = 1;
        page = await _repo.catalog(
          _sourceId,
          page: _catalogPage,
          category: '',
          force: force,
        );
        if (page.hasMore) _catalogPage++;
      }
      if (!mounted || generation != _generation) return;
      // 随机化：按 seed 洗牌，避免每次进推荐页/刷新都是固定顺序。
      // 每批用不同的偏移，保证「加载更多」追加的批次顺序也彼此不同。
      final shuffled = List<Drama>.from(page.items)
        ..shuffle(Random(_shuffleSeed + _items.length + (force ? 1 : 0)));
      setState(() {
        _items = more ? [..._items, ...shuffled] : shuffled;
        _hasMore = page.hasMore;
        _error = page.warning.isEmpty ? null : page.warning;
        _loading = _more = false;
      });
      // 推荐沉浸刷剧 B1：首屏数据就绪后预热元数据（详情/季列表），不创建播放
      // 计划、不缓冲视频——与「预开下一集」「长视频预缓冲」完全独立。
      // 错峰：延迟到首集起播、带宽空闲后再发请求，避免与首集 resolve 抢站源
      // 通道而拖慢起播；切出推荐 tab 时也会调度一次（更短延迟，天然错峰），
      // 让用户在其它 tab 逛的这段时间里缓存已备好、切回即顺畅。
      // 受「推荐预热」三段开关控制（判定在 _warmB1Ahead 内）。
      if (!more && mounted && generation == _generation) {
        _scheduleB1(const Duration(seconds: 3));
      }
      // 到底部且还有更多 → 继续拉，凑够一屏可刷的剧。
      if (_items.length <= 2 && _hasMore && !more) {
        unawaited(_load(more: true));
      }
    } catch (error) {
      if (!mounted || generation != _generation) return;
      if (_isCancellation(error) && retries < _cancelRetries) {
        // 静默重试：保持 loading 态、不写 error，避免闪现 context canceled。
        await _load(
          more: more,
          force: force,
          retries: retries + 1,
          skipGuard: true,
        );
        return;
      }
      setState(() {
        _loading = _more = false;
        _error = error.toString();
      });
    }
  }

  void _selectSource(String id) {
    if (id == _sourceId) return;
    // 记住刷剧流选择的站源，重启 app 后仍然沿用（与常规播放器 source 分开）。
    unawaited(widget.store.setRecommendSource(id));
    _resetWarm();
    setState(() {
      _sourceId = id;
      _items = const [];
      _hasMore = true;
      _error = null;
      _current = 0;
      _catalogPage = 1;
      _shuffleSeed = DateTime.now().microsecondsSinceEpoch;
    });
    unawaited(_load());
  }

  /// 顶部站源按钮：弹出选源面板，切换到其它站源后重新随机加载。
  Future<void> _pickSource() async {
    if (_allSources.isEmpty) return;
    final value = await showChoicePanel<String>(
      context: context,
      title: tr('选择站源'),
      options: [
        for (final site in _allSources) ChoiceOption(site.id, site.name),
      ],
      selected: _sourceId,
      grid: ChoiceGrid.sources,
      // 与首页「全部站源」面板一致：管理员可直接进入站源管理，
      // 省得退出到「我的 › 模块」。播放设置里的「推荐源」按钮同样走本方法。
      action: widget.store.profile.admin
          ? (
              label: tr('管理站源'),
              icon: Icons.tune_rounded,
              onPressed: () => openPage<void>(
                context,
                (_) => ModulesPage(store: widget.store),
              ),
            )
          : null,
      // 推荐刷剧页常被PlaybackPage全屏覆盖，此时本页 context 是全屏 Scaffold，
      // showAnchoredPanel 锚点 bottom≈屏高会算出面板高度为0（不可见）。大屏统一
      // 从右侧 dialog 弹出，避免锚点失效；手机端仍走底部面板不受影响。
      useDialog: true,
    );
    if (value == null || !mounted) return;
    _selectSource(value);
  }

  void _step(int delta) {
    if (_items.isEmpty) return;
    final target = (_current + delta).clamp(0, _items.length - 1);
    _pages.animateToPage(
      target,
      duration: const Duration(milliseconds: 260),
      curve: Curves.easeOut,
    );
  }

  void _onPageChanged(int index) {
    if (index == _current) return;
    setState(() {
      _current = index;
      // 新当前剧的真实集数：预热缓存里若已有则用，否则等 cell 回报。
      _currentEpisodes = _warmer.episodeCountOf(_items[index].id);
    });
    // 预开下一剧：随滑动推进预热窗口。
    _warmAhead();
    // 刷到最后几部且还有更多 → 自动加载下一批。
    if (index >= _items.length - 3 && _hasMore && !_more && !_loading) {
      unawaited(_load(more: true));
    }
  }

  @override
  Widget build(BuildContext context) {
    final source = _sources.isEmpty
        ? null
        : _sources.firstWhere(
            (s) => s.id == _sourceId,
            orElse: () => _sources.first,
          );
    return Scaffold(
      backgroundColor: Colors.black,
      body: Stack(
        fit: StackFit.expand,
        children: [
          if (_items.isEmpty)
            _emptyState()
          else
            PageView.builder(
              controller: _pages,
              scrollDirection: Axis.vertical,
              // 全屏播放时禁用外层换剧滑动：全屏播放器内部有自己的切集 PageView，
              // 锁屏时内层切集被置为 NeverScrollable，滑动手势会穿透到本外层
              // 触发切到下一部剧。全屏期间一律不换剧（未锁屏时切集由内层处理，
              // 锁屏时内外都不响应），退出全屏后恢复上滑换剧。
              physics: _fullscreen
                  ? const NeverScrollableScrollPhysics()
                  : null,
              itemCount: _items.length,
              onPageChanged: _onPageChanged,
              itemBuilder: (context, index) => _FeedCell(
                key: ValueKey(_items[index].id),
                store: widget.store,
                drama: _items[index],
                active: _pageActive && index == _current,
                warmer: _warmer,
                onEpisodes: (count) => _onCurrentEpisodes(_items[index].id, count),
              ),
            ),
          // 顶部「推荐 上滑换剧」条。
          // 进入标准全屏播放器时隐藏，让全屏画面独占屏幕。
          if (!_fullscreen)
            Positioned(top: 0, left: 0, right: 0, child: _topBar(source)),
        ],
      ),
    );
  }

  Widget _emptyState() {
    if (_loading) {
      return const ColoredBox(
        color: Colors.black,
        child: Center(child: CircularProgressIndicator()),
      );
    }
    return ColoredBox(
      color: Colors.black,
      child: Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                _error ?? tr('当前没有支持推荐的站源'),
                style: const TextStyle(color: Colors.white70, fontSize: 15),
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 12),
              OutlinedButton.icon(
                onPressed: () => unawaited(_load(force: true)),
                icon: const Icon(Icons.refresh_rounded),
                label: Text(tr('刷新推荐')),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _topBar(SourceSite? source) {
    final padding = MediaQuery.paddingOf(context);
    return Container(
      decoration: const BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [Color(0xB3000000), Color(0x00000000)],
        ),
      ),
      padding: EdgeInsets.fromLTRB(16, padding.top + 8, 12, 14),
      child: Row(
        children: [
          Text(
            tr('推荐'),
            style: const TextStyle(
              color: Colors.white,
              fontSize: 20,
              fontWeight: FontWeight.w800,
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              tr('上滑换剧'),
              style: const TextStyle(color: Colors.white70, fontSize: 12),
              overflow: TextOverflow.ellipsis,
            ),
          ),
          IconButton(
            tooltip: tr('刷新推荐'),
            icon: const Icon(Icons.refresh_rounded, color: Colors.white),
            onPressed: _loading ? null : () => unawaited(_load(force: true)),
          ),
          IconButton(
            tooltip: tr('上一部'),
            icon: const Icon(
              Icons.keyboard_arrow_up_rounded,
              color: Colors.white,
            ),
            onPressed: () => _step(-1),
          ),
          IconButton(
            tooltip: tr('下一部'),
            icon: const Icon(
              Icons.keyboard_arrow_down_rounded,
              color: Colors.white,
            ),
            onPressed: () => _step(1),
          ),
          if (source != null)
            Padding(
              padding: const EdgeInsets.only(left: 2),
              child: InkWell(
                onTap: _pickSource,
                borderRadius: BorderRadius.circular(12),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 6,
                    vertical: 4,
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        source.name,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(width: 2),
                      const Icon(
                        Icons.keyboard_arrow_down_rounded,
                        color: Colors.white,
                        size: 16,
                      ),
                    ],
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// 单部剧的刷剧页：仅当 [active] 时懒加载详情并创建播放器，
/// 滑走后释放，保证任意时刻只有一个播放器实例。
class _FeedCell extends StatefulWidget {
  const _FeedCell({
    super.key,
    required this.store,
    required this.drama,
    required this.active,
    required this.warmer,
    this.onEpisodes,
  });

  final LocalStore store;
  final Drama drama;
  final bool active;
  final _FeedNextWarmer warmer;
  /// 本剧真实集数加载完成后回报给页面，用于单集剧多预热几部剧。
  final ValueChanged<int>? onEpisodes;

  @override
  State<_FeedCell> createState() => _FeedCellState();
}

class _FeedCellState extends State<_FeedCell> {
  PlaybackHandle? _handle;
  String? _error;
  // 「本集是否已起播过」与「异步请求代际」分开管理：
  // - _started 只表达「是否允许/需要起播」，由 active 生命周期控制，切出时清零，
  //   切回时才能重新 _ensure 重建播放器（修复切回停在封面转圈不播的问题）。
  // - _generation 只做异步 _ensure 的竞态令牌，拦截切走前的旧请求结果；
  //   不再被用作起播守卫，否则切回时 _generation>0 会把重建一起挡掉。
  bool _started = false;
  int _generation = 0;

  @override
  void initState() {
    super.initState();
    recommendYield.addListener(_onYield);
    if (widget.active) _ensure();
  }

  /// 换源去别处播新片时由 SourceSwitchPage 发出的让位信号。
  /// 只停播当前正在播的 cell（其余 cell 无 handle，天然无操作）：
  /// pause + 保存进度但不释放 handle，用户返回推荐流仍停在原剧原位。
  void _onYield() {
    if (!mounted || !widget.active) return;
    final handle = _handle;
    if (handle == null) return;
    handle.session.stopForSourceSwitch();
  }

  @override
  void didUpdateWidget(covariant _FeedCell old) {
    super.didUpdateWidget(old);
    if (widget.active && !old.active) {
      _ensure();
    } else if (!widget.active && old.active) {
      _release();
    }
  }

  Future<void> _ensure() async {
    // 守卫只看「是否已起播」：_started=false（首次或切回）才进入。
    // _generation 不再参与守卫，只用于下面异步返回时的竞态校验。
    if (_handle != null || _started) return;
    _started = true;
    final generation = ++_generation;
    final repo = AppScope.of(context).repository;
    // 命中「预开下一剧」：详情/季列表/首集播放计划都已提前备好。
    // take 会移出缓存并移交播放计划所有权；后续无论走到哪个分支都要妥善处置。
    final warm = widget.warmer.take(widget.drama.id);
    PlaybackPlan? seedPlan = warm?.plan;
    final warmedIndex = warm?.startIndex;
    void releaseSeed() {
      final plan = seedPlan;
      seedPlan = null;
      if (plan != null) {
        unawaited(repo.release(plan.session).catchError((Object _) {}));
      }
    }

    try {
      // 详情与季列表并发拉取：detail action 不带 seasons，必须单独调 seasons
      // 才能让推荐流的选集面板出现「选季」标签（与正常播放器一致）。
      // 命中预热时直接用缓存，省掉两次网络往返；未命中时 detail/seasons 并发，
      // 再省一次网络往返（两接口互不依赖）。
      final warmDetail = warm?.detail;
      late final DramaDetail detail;
      late final List<DramaSeason> seasons;
      if (warmDetail != null) {
        detail = warmDetail;
        seasons = warm!.seasons;
      } else {
        final results = await Future.wait([
          repo.detail(widget.drama),
          repo.seasons(widget.drama).catchError((Object _) => <DramaSeason>[]),
        ]);
        detail = results[0] as DramaDetail;
        seasons = results[1] as List<DramaSeason>;
      }
      if (!mounted || generation != _generation) {
        releaseSeed();
        return;
      }
      if (detail.episodes.isEmpty) {
        releaseSeed();
        throw StateError(tr('暂无可播放的分集'));
      }
      if (!widget.active) {
        releaseSeed();
        return;
      }
      // 回报真实集数：单集剧据此把预热窗口从 2 部扩到 4 部。
      widget.onEpisodes?.call(detail.episodes.length);
      // 注入季列表：让推荐流选集面板也能切季。
      final detailWithSeasons = seasons.isEmpty
          ? detail
          : DramaDetail(
              detail.drama,
              detail.episodes,
              warning: detail.warning,
              seasons: seasons,
            );
      // 推荐刷剧流同样 honoring「预开下一集」偏好：播放后段提前备好下一集，
      // 切集更跟手。长视频预缓冲由 core_bridge 在 resolve/preload 时按全局
      // prebufferSize 统一注入，刷剧流自动生效，无需在此单独处理。
      final preopen = widget.store.playbackPreferences.preopens(
        television: AppScope.of(context).television,
      );
      // 命中预热直接复用其起始集（seedPlan 就是按这一集预热的）；
      // 未命中才现场用确定性函数算，保证每次刷到同一部剧起始集稳定。
      var start = warmedIndex ?? recommendStartIndex(
        detail.drama.id,
        detail.episodes.length,
      );
      if (start >= detail.episodes.length) start = 0;
      final handle = PlaybackHandle(
        repository: repo,
        store: widget.store,
        detail: detailWithSeasons,
        index: start,
        autoplay: true,
        preopen: preopen,
        // 推荐刷剧流刷过的剧不写入观看历史。
        recordHistory: false,
        // 只作用于推荐沉浸刷剧：预开策略改为「优先预开下一剧，
        // 本剧下一集推迟到进度过半」，并把预热到的首集计划种入播放器。
        feedMode: true,
        seedPlan: seedPlan,
      );
      // 计划所有权已转交 session，勿再释放。
      seedPlan = null;
      _handle = handle;
      if (mounted) setState(() {});
    } catch (error) {
      releaseSeed();
      if (!mounted || generation != _generation) return;
      setState(() => _error = error.toString());
    }
  }

  void _release() {
    _generation++; // 让进行中的旧 _ensure 结果失效（竞态令牌）
    _started = false; // 允许下次 active 变 true 时（切回）重新起播
    final handle = _handle;
    _handle = null;
    handle?.dispose();
  }

  @override
  void dispose() {
    _generation++;
    recommendYield.removeListener(_onYield);
    final handle = _handle;
    _handle = null;
    handle?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final handle = _handle;
    if (handle != null) {
      return PlaybackPage(store: widget.store, handle: handle, feedMode: true);
    }
    return _placeholder();
  }

  Widget _placeholder() {
    final drama = widget.drama;
    return Stack(
      fit: StackFit.expand,
      children: [
        if (drama.cover.isNotEmpty)
          Image.network(
            drama.cover,
            fit: BoxFit.cover,
            errorBuilder: (_, _, _) => const ColoredBox(color: Colors.black),
          ),
        const ColoredBox(color: Color(0x66000000)),
        Center(
          child: _error != null
              ? Icon(Icons.error_outline, color: Colors.white54, size: 40)
              : const CircularProgressIndicator(color: Colors.white),
        ),
        Positioned(
          left: 16,
          right: 16,
          bottom: 32,
          child: Text(
            drama.title,
            style: const TextStyle(
              color: Colors.white,
              fontSize: 16,
              fontWeight: FontWeight.w700,
            ),
            maxLines: 2,
          ),
        ),
      ],
    );
  }
}
