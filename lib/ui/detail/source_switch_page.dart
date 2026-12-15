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
/// 只有标题规范化后完全一致、或互为子串（番号带前后缀）的结果才算命中；
/// 不再取第一条兜底，避免中文剧名命中番号站不相干的第一条。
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
  bool _ready = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_ready) return;
    _ready = true;
    _repository = AppScope.of(context).repository;
    _query = widget.drama.title.trim();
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

  /// 判断某个候选标题是否与查询标题真正对应。
  ///
  /// 命中条件（规范化后）：
  /// 1. 完全一致；
  /// 2. 互为子串——番号常带前后缀（如前缀、分辨率、字幕标记），
  ///    因此「番号包含查询」或「查询包含番号」都算命中。
  /// 对不上就返回 false，绝不再取搜索结果第一条充数。
  static bool _isMatch(String query, String title) {
    final wanted = _normalize(query);
    final got = _normalize(title);
    if (wanted.isEmpty || got.isEmpty) return false;
    if (wanted == got) return true;
    return got.contains(wanted) || wanted.contains(got);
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
          final wanted = _normalize(_query);
          // 完全一致优先；否则取标题互为子串的（番号带前后缀的情况）。
          // 两者都找不到就保持 null——该模块不算命中，不再取第一条充数。
          Drama? exact;
          Drama? partial;
          for (final item in items) {
            final got = _normalize(item.title);
            if (wanted.isNotEmpty && got == wanted) {
              exact = item;
              break;
            }
            partial ??= _isMatch(_query, item.title) ? item : null;
          }
          hit.drama = exact ?? partial;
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

  void _play(Drama drama) => unawaited(
    openDrama(context, store: widget.store, drama: drama, autoplay: true),
  );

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
