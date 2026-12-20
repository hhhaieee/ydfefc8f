import 'dart:async';

import 'package:flutter/foundation.dart';

import 'app_language.dart';
import 'core_bridge.dart';
import 'models.dart';

class PlaybackPreloader extends ChangeNotifier {
  PlaybackPreloader(this.repository, {DateTime Function()? now})
    : _now = now ?? DateTime.now;

  /// 预加载结果默认保留时长。短剧一集通常几分钟，若只在拿到后保留 2 分钟，
  /// 开播初期就准备好的下一集会在一集中途过期，等于白准备。
  static const readyTtl = Duration(minutes: 15);

  final AppRepository repository;
  final DateTime Function() _now;
  PlaybackPlan? _ready;
  String? _identity;
  Timer? _delay;
  DateTime _expires = DateTime(2000), _retryAt = DateTime(2000);
  int _generation = 0;
  bool _closed = false, loading = false;
  String error = '';

  /// 正在进行中的预加载：切集时如果这一集还在解析（慢源可能要几十秒），
  /// 直接把等待中的结果交给切集后的 play 复用，而不是取消重来。
  Completer<PlaybackPlan?>? _pending;
  String? _pendingKey;
  bool _claimed = false;

  void _release(PlaybackPlan plan) =>
      unawaited(repository.release(plan.session).catchError((Object _) {}));

  bool get ready => _ready != null && _now().isBefore(_expires);

  String get status {
    if (_ready != null && _now().isBefore(_expires)) {
      final bytes = _ready!.prefetchedBytes;
      return _ready!.local
          ? tr('下一集已下载')
          : bytes > 0
          ? tr('下一集已准备 · 预取 {0} KB', [(bytes / 1024).ceil()])
          : tr('下一集播放地址已准备');
    }
    if (loading || _delay != null) return tr('正在准备下一集');
    return error.isNotEmpty ? tr('下一集预加载暂不可用，切集时会重新获取') : tr('播放后段提前准备下一集');
  }

  String _key(Drama drama, Episode episode, int quality, bool online) =>
      '${drama.id}\u0000${episode.number}\u0000$quality\u0000$online';

  DateTime _expiryFor(PlaybackPlan plan) {
    var expires = _now().add(readyTtl);
    if (plan.expiresAt > 0) {
      final authorizationExpiry = DateTime.fromMillisecondsSinceEpoch(
        plan.expiresAt,
      ).subtract(const Duration(seconds: 5));
      if (authorizationExpiry.isBefore(expires)) {
        expires = authorizationExpiry;
      }
    }
    return expires;
  }

  void prepare(
    Drama drama,
    Episode episode, {
    int quality = 0,
    bool online = false,
  }) {
    if (_closed) return;
    final identity = _key(drama, episode, quality, online);
    if (_identity != identity) {
      clear();
      _identity = identity;
    }
    if (_ready != null && !_now().isBefore(_expires)) {
      final expired = _ready!;
      _ready = null;
      _release(expired);
    }
    if (_ready != null ||
        loading ||
        _delay != null ||
        _now().isBefore(_retryAt)) {
      return;
    }
    final ticket = _generation;
    _delay = Timer(const Duration(milliseconds: 600), () {
      _delay = null;
      if (_closed || ticket != _generation) return;
      unawaited(
        _start(
          drama,
          episode,
          identity,
          ticket,
          quality: quality,
          online: online,
        ),
      );
    });
    notifyListeners();
  }

  Future<void> _start(
    Drama drama,
    Episode episode,
    String identity,
    int ticket, {
    int quality = 0,
    bool online = false,
  }) async {
    final pending = Completer<PlaybackPlan?>();
    _pending = pending;
    _pendingKey = identity;
    _claimed = false;
    loading = true;
    notifyListeners();
    PlaybackPlan? plan;
    DateTime? expiry;
    Object? failure;
    try {
      final result = await repository.preload(
        drama,
        episode,
        quality: quality,
        online: online,
      );
      if (result == null || result.url.isEmpty) {
        throw AppFailure(tr('未取得预加载结果'));
      }
      final expires = _expiryFor(result);
      if (!expires.isAfter(_now())) {
        _release(result);
        throw AppFailure(tr('下一集播放凭证即将过期'));
      }
      plan = result;
      expiry = expires;
    } catch (error) {
      failure = error;
    }
    if (_closed || ticket != _generation) {
      if (plan != null) await repository.release(plan.session);
      if (identical(_pending, pending)) {
        _pending = null;
        _pendingKey = null;
        loading = false;
        _claimed = false;
      }
      if (!pending.isCompleted) pending.complete(null);
      return;
    }
    if (identical(_pending, pending)) {
      _pending = null;
      _pendingKey = null;
    }
    loading = false;
    if (plan != null && expiry != null) {
      if (_claimed) {
        // 已被切集流程认领：直接把地址交回去，不落到 ready 里触发预开。
        _claimed = false;
        error = '';
        pending.complete(plan);
        return;
      }
      _ready = plan;
      _identity = identity;
      _expires = expiry;
      error = '';
      pending.complete(plan);
      notifyListeners();
      return;
    }
    error = (failure ?? AppFailure(tr('未取得预加载结果'))).toString();
    _retryAt = _now().add(const Duration(seconds: 30));
    pending.complete(null);
    notifyListeners();
  }

  /// 切集时接上仍在进行的预加载（同一集）。返回的 Future 完成时给出该计划，
  /// 取消/失败时为 null；没有可复用的进行中任务时返回 null。
  ///
  /// 调用后本次加载归切集流程所有：即使随后 preloader 被 clear，也会先
  /// 等这次加载完成并由调用方决定使用或释放。
  Future<PlaybackPlan?>? join(
    Drama drama,
    Episode episode, {
    int quality = 0,
    bool online = false,
  }) {
    if (_closed || !loading || _pending == null || _pending!.isCompleted) {
      return null;
    }
    if (_pendingKey != _key(drama, episode, quality, online)) return null;
    _claimed = true;
    return _pending!.future;
  }

  /// 用外部（推荐沉浸刷剧）预热好的播放计划填充缓存，让首次 play(index) 直接
  /// 命中 warmed 路径，省掉一次 resolve 网络往返。
  ///
  /// 刻意不 notifyListeners：seed 发生在 session 构造期，若此刻 _prime 被触发，
  /// 它会按「下一集」identity 调用 take 并把尚未消费的 seed 清掉。
  void seed(
    Drama drama,
    Episode episode,
    PlaybackPlan plan, {
    int quality = 0,
    bool online = false,
  }) {
    final old = _ready;
    _ready = null;
    _identity = null;
    _delay?.cancel();
    _delay = null;
    _generation++;
    _cancelPending();
    if (old != null && old.session != plan.session) {
      unawaited(repository.release(old.session).catchError((Object _) {}));
    }
    if (_closed) {
      unawaited(repository.release(plan.session).catchError((Object _) {}));
      return;
    }
    _identity = _key(drama, episode, quality, online);
    _ready = plan;
    final expires = _expiryFor(plan);
    _expires = expires.isAfter(_now()) ? expires : _now();
    _retryAt = DateTime(2000);
    error = '';
  }

  PlaybackPlan? take(
    Drama drama,
    Episode episode, {
    int quality = 0,
    bool online = false,
  }) {
    final identity = _key(drama, episode, quality, online);
    if (_identity != identity || !_now().isBefore(_expires)) return null;
    final result = _ready;
    _ready = null;
    _identity = null;
    _expires = DateTime(2000);
    return result;
  }

  /// 暂停/缓冲期间只停掉「还没发起」的 600ms 延迟任务；已经在路上的预加载
  /// 继续完成，慢源解析几十秒，取消重来代价太大。
  void hold() {
    if (_delay == null) return;
    _delay!.cancel();
    _delay = null;
    if (!_closed) notifyListeners();
  }

  void _cancelPending() {
    final pending = _pending;
    _pending = null;
    _pendingKey = null;
    _claimed = false;
    loading = false;
    if (pending != null && !pending.isCompleted) pending.complete(null);
  }

  void pause() {
    final changed = loading || _delay != null;
    _generation++;
    _delay?.cancel();
    _delay = null;
    if (loading) {
      unawaited(repository.cancelPreload().catchError((Object _) {}));
    }
    _cancelPending();
    if (changed && !_closed) notifyListeners();
  }

  void clear() {
    pause();
    final old = _ready;
    _ready = null;
    _identity = null;
    _retryAt = DateTime(2000);
    error = '';
    if (old != null) _release(old);
    if (!_closed) notifyListeners();
  }

  @override
  void dispose() {
    _closed = true;
    clear();
    super.dispose();
  }
}
