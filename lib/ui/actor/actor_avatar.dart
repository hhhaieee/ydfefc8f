import 'dart:io';

import 'package:flutter/material.dart';

import '../../actress.dart';
import '../../core_bridge.dart';
import '../../local_store.dart';
import '../app_scope.dart';

/// 演员圆形头像。
/// 1) 先用源站头像（native 缓存 key=sourceId+id，复用 Referer/UA）；
/// 2) 源站无头像/加载失败且重试耗尽后，走外部回退（默认开启，可被设置关闭）；
/// 3) 回退只产出展示用图片，绝不写回演员实体。关闭状态下零外部请求。
class ActorAvatar extends StatefulWidget {
  const ActorAvatar({
    super.key,
    required this.actress,
    this.size = 48,
    this.retryable = true,
    this.store,
  });
  final Actress actress;
  final double size;
  final bool retryable;

  /// 传入 store 才会启用外部回退；不传则永远只走源站头像。
  final LocalStore? store;

  @override
  State<ActorAvatar> createState() => _ActorAvatarState();
}

class _ActorAvatarState extends State<ActorAvatar> {
  Future<String>? _sourceFile;
  String? _displayPath;
  int _attempt = 0;
  bool _retryQueued = false;
  bool _fallbackStarted = false;
  late AppRepository _repository;
  static const _maxAttempts = 2;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _repository = AppScope.of(context).repository;
    if (_sourceFile == null && _attempt == 0 && _displayPath == null) {
      _loadSource();
    }
  }

  @override
  void didUpdateWidget(covariant ActorAvatar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.actress.key != widget.actress.key ||
        oldWidget.actress.avatarUrl != widget.actress.avatarUrl) {
      _reset();
      _loadSource();
    }
  }

  void _reset() {
    _attempt = 0;
    _displayPath = null;
    _fallbackStarted = false;
    _sourceFile = null;
  }

  void _loadSource() {
    final url = widget.actress.avatarUrl;
    if (url == null || url.isEmpty) {
      _sourceFile = null;
      // 源站没给头像 → 直接尝试回退（若开关开）。
      _tryFallback();
      return;
    }
    setState(() {
      _sourceFile = _repository.actressAvatar(
        widget.actress,
        force: _attempt > 0,
      );
    });
  }

  void _onSourceFailed() {
    if (widget.retryable && _attempt < _maxAttempts - 1) {
      _queueRetry();
      return;
    }
    // 重试耗尽 → 尝试外部回退。
    _tryFallback();
  }

  void _queueRetry() {
    if (_retryQueued) return;
    _retryQueued = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _retryQueued = false;
      if (!mounted || _attempt >= _maxAttempts - 1) return;
      setState(() {
        _attempt++;
        _loadSource();
      });
    });
  }

  Future<void> _tryFallback() async {
    final store = widget.store;
    if (_fallbackStarted || store == null || !store.actorAvatarFallback) {
      return; // 关闭状态：零外部请求，连缓存也不查。
    }
    _fallbackStarted = true;
    final aliases = await resolveActorAliases(store.actorAliasOverrides);
    if (!mounted) return;
    final result = await _repository.externalActorAvatar(
      widget.actress,
      aliases: aliases,
      tmdbKey: store.tmdbApiKey,
      porndbToken: store.thePornDbToken,
    );
    if (!mounted || result.path.isEmpty) return;
    setState(() => _displayPath = result.path);
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final placeholder = _placeholder(colors);
    if (_displayPath != null) {
      return _image(File(_displayPath!), placeholder);
    }
    return ClipOval(
      child: SizedBox(
        width: widget.size,
        height: widget.size,
        child: _sourceFile == null
            ? placeholder
            : FutureBuilder<String>(
                future: _sourceFile,
                builder: (context, snapshot) {
                  if (snapshot.connectionState != ConnectionState.done) {
                    return placeholder;
                  }
                  final path = snapshot.hasError ? '' : snapshot.data ?? '';
                  if (path.isEmpty) {
                    _onSourceFailed();
                    return placeholder;
                  }
                  return _image(File(path), placeholder);
                },
              ),
      ),
    );
  }

  Widget _image(File file, Widget placeholder) => ClipOval(
    child: SizedBox(
      width: widget.size,
      height: widget.size,
      child: Image.file(
        file,
        fit: BoxFit.cover,
        width: widget.size,
        height: widget.size,
        errorBuilder: (_, _, _) => placeholder,
      ),
    ),
  );

  Widget _placeholder(ColorScheme colors) {
    final initial =
        normalizeActorName(widget.actress.name).characters.firstOrNull ?? '?';
    return Container(
      color: colors.brightness == Brightness.dark
          ? const Color(0xFF2A2A2A)
          : colors.surfaceContainerHighest,
      alignment: Alignment.center,
      child: Text(
        initial,
        style: TextStyle(
          color: colors.onSurface.withValues(alpha: 0.6),
          fontSize: widget.size * 0.4,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }
}
