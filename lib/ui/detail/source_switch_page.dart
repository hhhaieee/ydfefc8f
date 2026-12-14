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
/// 为提高命中质量，优先选标题规范化后与当前标题完全一致的结果，否则取第一条。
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
          hit.drama = items.firstWhere(
            (item) => wanted.isNotEmpty && _normalize(item.title) == wanted,
            orElse: () => items.first,
          );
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
