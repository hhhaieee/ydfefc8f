import 'dart:async';

import 'package:flutter/material.dart';

import '../../app_language.dart';
import '../../core_bridge.dart';
import '../../local_store.dart';
import '../../models.dart';
import '../app_scope.dart';
import '../player/playback_launcher.dart';

/// 换源播放页：用当前影片标题，在其它同类的已启用模块里并发搜索，
/// 只列出有命中的模块名；点模块名即以该模块的命中影片直接进入播放。
///
/// 跨模块没有统一影片 ID，匹配只能基于标题（番号站常把番号放在标题里）。
/// 优先取标题完全一致的结果，否则取搜索结果第一条（保证命中率与番号名稳定）；
/// 例外：中文剧名不命中番号站——查询含中文、结果标题为番号格式时跳过，
/// 避免中文剧名错命中番号站不相干的第一条（如「神瞳觉醒」命中 HRSM-178）。
class SourceSwitchPage extends StatefulWidget {
  const SourceSwitchPage({
    super.key,
    required this.store,
    required this.drama,
  });

  final LocalStore store;
  final Drama drama;

  @override
  State<SourceSwitchPage> createState() => _SourceSwitchPageState();
}

class _SourceHit {
  _SourceHit(this.site);
  final SourceSite site;
  bool loading = true;
  String error = '';
  Drama? drama;
}

class _SourceSwitchPageState extends State<SourceSwitchPage> {
  late final AppRepository _repository;
  late final List<_SourceHit> _hits;
  late final String _query;
  // 若当前影片标题以番号开头，则只用番号跨站搜索并严格要求番号命中，
  // 避免「番号+中文」整串模糊搜索命中不相干的第一条（如 DSAM-020 → Blacked Fresh Cookies）。
  late final bool _hasCode;
  late final String _codeNorm;
  bool _ready = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_ready) return;
    _ready = true;
    _repository = AppScope.of(context).repository;
    final rawTitle = widget.drama.title.trim();
    // 番号通常在标题最前（DSAM-020 / MDSR0005-3 / 259LUXU-123 / ABC123）。
    // 只认开头一段，避免把正片中文描述里的东西当番号。
    final code = _extractCode(rawTitle);
    _hasCode = code != null;
    _codeNorm = code == null ? '' : _normalize(code);
    _query = code ?? rawTitle;
    // 只在同类（限制级 / 普通）且已启用的其它模块中查找，排除当前模块。
    final adult = SourceSite.isAdult(widget.drama.source);
    final candidates = widget.store.sources.where(
      (site) => site.id != widget.drama.source && site.adult == adult,
    );
    _hits = [for (final site in candidates) _SourceHit(site)];
    for (final hit in _hits) {
      unawaited(_search(hit));
    }
  }

  /// 规范化标题：忽略大小写与符号，便于番号/中文标题跨站比对。
  static String _normalize(String text) {
    return text.toLowerCase().replaceAll(RegExp(r'[^a-z0-9\u4e00-\u9fa5]'), '');
  }

  /// 查询标题是否为中文剧名（含中文字符）。番号查询本身不含中文。
  static bool _isChineseQuery(String text) {
    return RegExp(r'[\u4e00-\u9fa5]').hasMatch(text);
  }

  /// 结果标题是否为番号格式：不含中文、同时含字母与数字、
  /// 且只由字母/数字/点/连字符/下划线构成（如 HRSM-178、MDSR0005-3）。
  /// 带空格的普通片名不算番号，避免误伤。
  static bool _isCodeTitle(String title) {
    final t = title.trim();
    if (t.isEmpty) return false;
    if (RegExp(r'[\u4e00-\u9fa5]').hasMatch(t)) return false;
    if (!RegExp(r'[A-Za-z]').hasMatch(t) || !RegExp(r'[0-9]').hasMatch(t)) {
      return false;
    }
    return RegExp(r'^[A-Za-z0-9._\-]+$').hasMatch(t);
  }

  /// 从标题开头提取番号；取不到返回 null。
  /// 覆盖常见写法：DSAM-020 / ABP-123 / MDSR-892A / MDSR0005-3 /
  /// 259LUXU-123 / ABC123。只匹配开头，避免命中中文描述里的零碎字母数字。
  static final RegExp _codeAtStart = RegExp(
    r'^\s*([0-9]{2,4}[A-Z]{2,10}-?[0-9]{2,6}|[A-Z]{1,12}-[0-9]{2,6}[A-Z]{0,3}|[A-Z]{1,12}[0-9]{2,6}(?:-[0-9]{1,3})?)',
    caseSensitive: false,
  );
  static String? _extractCode(String title) {
    final m = _codeAtStart.firstMatch(title);
    return m?.group(1);
  }

  Future<void> _search(_SourceHit hit) async {
    try {
      final page = await _repository.catalog(
        hit.site.id,
        query: _query,
        page: 1,
        force: true,
      );
      if (!mounted) return;
      setState(() {
        hit.loading = false;
        hit.error = '';
        final items = page.items;
        if (items.isNotEmpty) {
          if (_hasCode) {
            // 番号查询：只认「番号格式且番号相同」的结果，绝不用第一条兜底。
            // 否则 DSAM-020 的模糊搜索结果里，Blacked Fresh Cookies 这类
            // 普通英文片名会被 usable.first 选中，跳到完全不相干的影片。
            final codeHits = items
                .where(
                  (item) =>
                      _isCodeTitle(item.title) &&
                      _normalize(item.title) == _codeNorm,
                )
                .toList();
            if (codeHits.isNotEmpty) hit.drama = codeHits.first;
          } else {
            // 纯中文剧名查询：番号格式的结果一律不是这部片，先过滤掉；
            // 再按完全一致优先、否则取第一条（原逻辑，仅对非番号查询保留）。
            final usable = _isChineseQuery(_query)
                ? items.where((item) => !_isCodeTitle(item.title)).toList()
                : items;
            if (usable.isNotEmpty) {
              final wanted = _normalize(_query);
              Drama? exact;
              for (final item in usable) {
                if (wanted.isNotEmpty && _normalize(item.title) == wanted) {
                  exact = item;
                  break;
                }
              }
              hit.drama = exact ?? usable.first;
            }
          }
        }
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        hit.loading = false;
        hit.drama = null;
        hit.error = error.toString();
      });
    }
  }

  void _play(Drama drama) {
    // 换源去别处播新片前，先让推荐刷剧流停播：从推荐进详情时推荐播放器
    // 被故意保活（返回续播），若不在这里让位，新片与推荐原片会双播放双出声。
    // 用全局信号而非直接持有 session，避免详情页与推荐页互相耦合。
    recommendYield.value++;
    unawaited(
      openDrama(context, store: widget.store, drama: drama, autoplay: true),
    );
  }

  bool get _searching => _hits.any((hit) => hit.loading);
  List<_SourceHit> get _matched =>
      _hits.where((hit) => hit.drama != null).toList();

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final matched = _matched;
    return Scaffold(
      appBar: AppBar(
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(tr('换源播放')),
            Text(
              widget.drama.title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.normal,
                color: colors.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
      body: Column(
        children: [
          if (_searching) const LinearProgressIndicator(minHeight: 2),
          Expanded(
            child: matched.isEmpty
                ? _empty(colors)
                : ListView.separated(
                    padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
                    itemCount: matched.length,
                    separatorBuilder: (_, _) => const SizedBox(height: 10),
                    itemBuilder: (context, index) =>
                        _tile(matched[index], colors),
                  ),
          ),
        ],
      ),
    );
  }

  Widget _empty(ColorScheme colors) {
    if (_searching) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const CircularProgressIndicator(),
            const SizedBox(height: 14),
            Text(
              tr('正在其他模块搜索'),
              style: TextStyle(color: colors.onSurfaceVariant),
            ),
          ],
        ),
      );
    }
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.travel_explore_outlined,
              size: 48,
              color: colors.onSurfaceVariant,
            ),
            const SizedBox(height: 14),
            Text(
              tr('其他模块没有找到这部影片'),
              textAlign: TextAlign.center,
              style: TextStyle(color: colors.onSurfaceVariant),
            ),
          ],
        ),
      ),
    );
  }

  Widget _tile(_SourceHit hit, ColorScheme colors) {
    final drama = hit.drama!;
    return Card(
      color: colors.surfaceContainerLow,
      clipBehavior: Clip.antiAlias,
      child: ListTile(
        leading: CircleAvatar(
          backgroundColor: colors.primaryContainer,
          child: Icon(Icons.play_arrow_rounded, color: colors.onPrimaryContainer),
        ),
        title: Text(
          hit.site.name,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(fontWeight: FontWeight.w700),
        ),
        subtitle: Text(
          drama.title,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
        trailing: const Icon(Icons.chevron_right),
        onTap: () => _play(drama),
      ),
    );
  }
}
