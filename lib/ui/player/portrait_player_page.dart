import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';

import '../../app_language.dart';
import '../../desktop_player_bindings.dart';
import '../../diary_service.dart';
import '../../local_store.dart';
import '../../models.dart';
import '../../playback_preferences.dart';
import '../../playback_session.dart';
import '../app_scope.dart';
import '../detail/detail_page.dart';
import '../downloads/download_actions.dart';
import '../shell/app_shell.dart';
import '../theme/app_theme.dart';
import '../theme/motion.dart';
import '../widgets/contained_slider.dart';
import '../widgets/follow_button.dart';
import 'danmaku_overlay.dart';
import 'episode_grid.dart';
import 'fade_presence.dart';
import 'mini_player.dart';
import 'playback_sheets.dart';
import 'cast_page.dart';
import 'playback_handle.dart';
import 'player_home_button.dart';
import 'player_lock.dart';
import 'player_surface.dart';
import 'player_input.dart';
import 'player_video.dart';
import 'swipe_controls.dart';

const _maskHeight = 68.0;

String _status(Drama drama) =>
    drama.releaseLabel == tr('状态未知') ? '' : '${drama.releaseLabel} · ';

class PortraitPlayerPage extends StatefulWidget {
  const PortraitPlayerPage({
    super.key,
    required this.store,
    required this.handle,
    this.onFullscreen,
    this.onExit,
    this.onShortcutFullscreen,
    this.onMiniWindow,
    this.feedMode = false,
  });
  final LocalStore store;
  final PlaybackHandle handle;
  final VoidCallback? onFullscreen;
  /// 退出/返回时优先回调（推荐刷剧流的竖屏全屏态用它回到刷剧流）。
  /// 不传时退回默认的 Navigator.maybePop。
  final VoidCallback? onExit;
  final VoidCallback? onShortcutFullscreen;
  final VoidCallback? onMiniWindow;
  /// 推荐刷剧流内嵌：禁用内部切集滑动，上滑手势交给外层换剧 PageView。
  final bool feedMode;

  @override
  State<PortraitPlayerPage> createState() => _PortraitPlayerPageState();
}

class _PortraitPlayerPageState extends State<PortraitPlayerPage>
    with WidgetsBindingObserver {
  late final _pages = PageController(initialPage: _session.index);
  late final _inputs = PlayerInputController(
    session: () => _session,
    scope: PlayerInputScope.portrait,
    onFullscreen: widget.onShortcutFullscreen ?? widget.onFullscreen,
    onHint: _say,
  );
  final List<StreamSubscription<dynamic>> _subscriptions = [];
  Player? _bound;
  Timer? _hintTimer;
  String _hint = '';
  bool _scrolling = false;
  bool _edgeHinted = false;
  bool _holding = false;
  int _sheets = 0;
  bool _lockArmed = false;
  int _heldIndex = -1;
  bool _dragging = false;
  double? _seekValue;
  double? _seekTarget;
  Timer? _seekTimer;
  Timer? _idleTimer;
  bool _idle = false;
  bool _quietSwitch = false;
  /// 手动切集加载超过 3 秒才显示独立返回键：避免短暂加载时返回键闪现。
  Timer? _loadingBackTimer;
  bool _showLoadingBack = false;
  bool _lastLoading = false;
  /// 推荐沉浸刷剧：菜单是否由用户主动点屏呼出。
  /// 切剧/加载/切集都不自动置位，保证上下滑剧全程纯净画面。
  bool _feedChromeVisible = false;
  Timer? _feedChromeTimer;
  late bool _lastPaused = _session.paused;
  late int _lastIndex = _session.index;
  bool _immersive = false;
  EdgeInsets _bars = EdgeInsets.zero;
  final _pointers = <int, Offset>{};
  double? _pinchFrom;
  double _pinchBase = 1;
  double _zoom = 1;
  bool _snapping = false;

  PlaybackSession get _session => widget.handle.session;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _session.addListener(_changed);
    _bind();
    _wake();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _session.removeListener(_changed);
    for (final subscription in _subscriptions) {
      unawaited(subscription.cancel());
    }
    _hintTimer?.cancel();
    _seekTimer?.cancel();
    _idleTimer?.cancel();
    _feedChromeTimer?.cancel();
    _loadingBackTimer?.cancel();
    if (_immersive) {
      unawaited(
        SystemChrome.setEnabledSystemUIMode(
          SystemUiMode.edgeToEdge,
        ).catchError((Object _) {}),
      );
    }
    _pages.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final visible = playerVisible(state);
    // 锁屏状态下切到后台：自动解锁，回到前台可直接操作。
    if (!visible && _session.locked) _session.setLocked(false);
    _session.setForeground(visible);
  }

  /// 打开剧集详情返回后的播放态校准（仅推荐沉浸刷剧态）：
  /// iOS 上 push/pop 详情页不改变 App 生命周期，刷剧播放器被详情覆盖期间，
  /// 原生视频层/音频会话进入「底层 state.playing 仍为 true、画面却卡住」的
  /// 假播放态；返回后没有任何回调纠正它，用户普通点按走 togglePlayback 的
  /// !state.playing 翻转会把第一下算成暂停，于是要点两下才能续播。
  /// 这里在详情页 pop 返回后纠偏：若底层在播却卡住（假播放态），用
  /// pause→延迟→seek→play 强制 mpv 重建渲染层与音频链路（复用画中画
  /// 2.0.175 已验证方案）；若确实处于暂停态则显式幂等播放。仅 widget.feedMode
  /// 刷剧态生效，常规竖屏播放器行为不变。
  Future<void> _openFeedDetail(Drama drama) async {
    await openPage<void>(
      context,
      (_) => DetailPage(
        store: widget.store,
        drama: drama,
        suppressDirectPlay: widget.feedMode,
      ),
    );
    if (!widget.feedMode || !mounted) return;
    final session = _session;
    final st = session.player.state;
    // 诊断探针：记录详情页返回后的真实播放态，便于定位为何要点两下才播。
    DiaryService.add(
      '[刷剧详情返回] ready=${session.ready} paused=${session.paused} '
      'playing=${st.playing} buffering=${st.buffering} '
      'completed=${st.completed} pos=${st.position.inSeconds}s',
    );
    if (!session.ready || session.player.state.completed) return;
    if (st.playing) {
      // 假播放态：底层 state.playing=true 但画面停住。此时 wantPlaying:true 走的是
      // 幂等 player.play()，对已在播的假态无效（2.0.175 同类坑）。必须像用户手动那样
      // pause→延迟→seek→play 真正翻转一次，强制 mpv 重建视频渲染层与音频链路。
      DiaryService.add('[刷剧详情返回] 检出假播放态，pause→seek→play 重建');
      final player = session.player;
      final position = st.position;
      final hasPosition =
          st.duration > Duration.zero && position > Duration.zero;
      unawaited(() async {
        try {
          await player.pause();
          await Future<void>.delayed(const Duration(milliseconds: 120));
          if (hasPosition) await player.seek(position);
          await player.play();
          if (mounted) {
            DiaryService.add('[刷剧详情返回] 恢复完成 playing=${player.state.playing}');
          }
        } catch (error) {
          DiaryService.add('[刷剧详情返回] 恢复失败：$error');
        }
      }());
    } else {
      // 真暂停态：显式目标幂等播放即可。
      session.togglePlayback(wantPlaying: true);
    }
  }

  void _bind() {
    final player = _session.player;
    if (identical(player, _bound)) return;
    _bound = player;
    for (final subscription in _subscriptions) {
      unawaited(subscription.cancel());
    }
    _subscriptions.clear();
    final stream = player.stream;
    _subscriptions.add(
      stream.position.listen((position) {
        final target = _seekTarget;
        if (target != null && (position.inMilliseconds - target).abs() < 1000) {
          _endSeek();
        }
      }),
    );
    for (final changes in [stream.duration, stream.buffering, stream.playing]) {
      _subscriptions.add(changes.listen((_) => _refresh()));
    }
  }

  void _changed() {
    _bind();
    if (_holding && _session.index != _heldIndex) _pressEnd();
    if (!_scrolling &&
        _pages.hasClients &&
        _pages.page?.round() != _session.index) {
      _pages.jumpToPage(_session.index);
    }
    _refresh();
  }

  void _wake() {
    _idleTimer?.cancel();
    _idle = false;
    _quietSwitch = false;
    _idleTimer = Timer(const Duration(seconds: 3), () {
      if (mounted) setState(() => _idle = true);
    });
  }

  /// 推荐沉浸刷剧的单击：菜单隐藏时先呼出菜单，菜单可见时才切换播放/暂停。
  /// 常规播放器不受影响（仍走 togglePlayback）。
  void _feedTap() {
    if (!_chromeShown) {
      // 沉浸刷剧：只有用户主动点屏才呼出菜单，并延时自动收起。
      // 必须包在 setState 里重建，否则第一下点屏不会显示菜单。
      setState(() {
        _feedChromeVisible = true;
      });
      _armFeedChromeHide();
      return;
    }
    _session.togglePlayback();
    // 点屏操作后续约菜单继续保持可见，交给 idle 计时自然收起。
    _armFeedChromeHide();
  }

  /// 呼出菜单后延时收起（沉浸刷剧专用，不触碰常规播放器的 _wake/_idle 逻辑）。
  void _armFeedChromeHide() {
    _feedChromeTimer?.cancel();
    _feedChromeTimer = Timer(const Duration(seconds: 3), () {
      if (mounted) setState(() => _feedChromeVisible = false);
    });
  }

  bool get _chromeShown {
    if (widget.feedMode) {
      // 沉浸刷剧：菜单完全由用户主动点屏（_feedChromeVisible）驱动。
      // 切剧（新 PlaybackPage initState）、加载、静默切集都不再自动弹菜单；
      // 仅在出错时保留菜单以暴露重试等入口。
      return !_session.locked && (_feedChromeVisible || _session.error != null);
    }
    return !_session.locked &&
        (!_session.store.playbackPreferences.autoHideControls ||
            !_idle ||
            _dragging ||
            _session.paused ||
            _session.error != null ||
            _session.loading && !_quietSwitch);
  }

  void _lock() {
    if (_holding) _pressEnd();
    unawaited(HapticFeedback.selectionClick());
    _session.setLocked(true);
    // 暂停状态下点锁屏：恢复播放（横/竖屏一致）。
    if (_session.paused) _session.togglePlayback();
    _say(tr('已锁定，点屏幕显示锁图标'));
  }

  void _unlock() {
    unawaited(HapticFeedback.selectionClick());
    _session.setLocked(false);
    _wake();
    _say(tr('已解锁'));
  }

  void _syncSystemBars() {
    final immersive =
        !desktopPlatform &&
        _session.store.playbackPreferences.hideSystemBars &&
        !_chromeShown;
    if (immersive == _immersive) return;
    _immersive = immersive;
    unawaited(
      SystemChrome.setEnabledSystemUIMode(
        immersive ? SystemUiMode.immersiveSticky : SystemUiMode.edgeToEdge,
      ).catchError((Object _) {}),
    );
  }

  Widget _chrome(Widget child) {
    final shown = _chromeShown;
    return IgnorePointer(
      ignoring: !shown,
      child: AnimatedOpacity(
        opacity: shown ? 1 : 0,
        duration: Motion.of(context, Motion.medium),
        curve: Motion.standard,
        child: child,
      ),
    );
  }

  void _refresh() {
    final switched = _session.index != _lastIndex;
    if (_session.paused != _lastPaused || switched) {
      final quiet = switched && _idle && !_session.paused;
      _lastPaused = _session.paused;
      _lastIndex = _session.index;
      if (quiet) {
        _quietSwitch = true;
      } else {
        _wake();
      }
    }
    _syncLoadingBackTimer(forceRestart: switched);
    if (mounted) setState(() {});
  }

  /// 手动切集加载超过 3 秒才显示独立返回键。
  /// 短暂加载（<3s）不显示，避免返回键闪现破坏画面；
  /// 真正卡住（一直转圈）时才出现一个返回键保证可退出。
  void _syncLoadingBackTimer({bool forceRestart = false}) {
    if (widget.feedMode) return; // 沉浸刷剧有自己的顶栏，不参与。
    final loading = _session.loading;
    if (!loading) {
      // 未在加载（含加载完成/出错）：取消计时并复位。
      if (_loadingBackTimer != null || _showLoadingBack) {
        _loadingBackTimer?.cancel();
        _loadingBackTimer = null;
        _showLoadingBack = false;
      }
      _lastLoading = false;
      return;
    }
    // 刚进入加载，或切到了新的一集：重新计时 3 秒。
    if (forceRestart || !_lastLoading) {
      _loadingBackTimer?.cancel();
      _showLoadingBack = false;
      _loadingBackTimer = Timer(const Duration(seconds: 3), () {
        _loadingBackTimer = null;
        if (mounted && _session.loading && !_showLoadingBack) {
          setState(() => _showLoadingBack = true);
        }
      });
    }
    _lastLoading = true;
  }

  void _endSeek() {
    _seekTimer?.cancel();
    _seekTarget = null;
    _seekValue = null;
  }

  void _say(String text) {
    _hintTimer?.cancel();
    setState(() => _hint = text);
    _hintTimer = Timer(const Duration(milliseconds: 1200), () {
      if (mounted) setState(() => _hint = '');
    });
  }

  bool _scrolled(ScrollNotification notification) {
    if (notification.depth != 0) return false;
    final metrics = notification.metrics;
    if (notification is ScrollStartNotification &&
        notification.dragDetails != null) {
      _edgeHinted = false;
      setState(() => _scrolling = true);
    } else if (notification is ScrollUpdateNotification && _scrolling) {
      if (!_edgeHinted && metrics.pixels < metrics.minScrollExtent - 40) {
        _edgeHinted = true;
        _say(tr('已经是第一集'));
      } else if (!_edgeHinted &&
          metrics.pixels > metrics.maxScrollExtent + 40) {
        _edgeHinted = true;
        _say(tr('已经是最后一集'));
      }
    } else if (notification is ScrollEndNotification) {
      final page = (metrics.pixels / metrics.viewportDimension).round();
      if (_scrolling) setState(() => _scrolling = false);
      if (page != _session.index &&
          page >= 0 &&
          page < _session.detail.episodes.length) {
        unawaited(_session.play(page));
        setState(_wake);
      }
    }
    return false;
  }

  double _fitWidth(VideoFit fit, Size video) => fit
      .size(
        MediaQuery.sizeOf(context),
        video,
        MediaQuery.devicePixelRatioOf(context),
      )
      .width;

  (double, double) get _zoomRange {
    final video = _session.videoSize;
    if (video == null || _session.audio || MediaQuery.sizeOf(context).isEmpty) {
      return (1, 1);
    }
    final width = _fitWidth(_session.videoFit, video);
    return (
      _fitWidth(VideoFit.auto, video) / width,
      _fitWidth(VideoFit.crop, video) / width,
    );
  }

  bool get _pinching => _pinchFrom != null;

  double get _span {
    final [first, second, ...] = _pointers.values.toList();
    return (first - second).distance;
  }

  void _pointerDown(PointerDownEvent event) {
    // 推荐刷剧流禁用双指缩放等手势，只保留外层切剧与单击播放/暂停。
    if (_session.locked || widget.feedMode) return;
    _pointers[event.pointer] = event.position;
    if (_pointers.length != 2) return;
    if (_holding) _pressEnd();
    setState(() {
      _pinchFrom = math.max(_span, 1);
      _pinchBase = _zoom;
    });
  }

  void _pointerMove(PointerMoveEvent event) {
    if (_session.locked) return;
    if (!_pointers.containsKey(event.pointer)) return;
    _pointers[event.pointer] = event.position;
    final from = _pinchFrom;
    if (from == null || _pointers.length != 2) return;
    final (low, high) = _zoomRange;
    setState(() => _zoom = (_pinchBase * _span / from).clamp(low, high));
  }

  void _pointerUp(PointerEvent event) {
    final from = _pinchFrom;
    if (from != null && _pointers.length == 2) _settleZoom();
    _pointers.remove(event.pointer);
    if (_pointers.isEmpty && from != null) setState(() => _pinchFrom = null);
  }

  void _settleZoom() {
    final fit = _session.videoFit;
    final video = _session.videoSize;
    final (low, high) = _zoomRange;
    final threshold = fit == VideoFit.crop
        ? high - (high - low) * .3
        : low + (high - low) * .3;
    final target =
        video == null || high - low <= .01 || (_zoom - _pinchBase).abs() < .05
        ? fit
        : _zoom > threshold
        ? VideoFit.crop
        : VideoFit.auto;
    if (target == fit) return setState(() => _zoom = 1);
    setState(() {
      _snapping = true;
      _zoom *= _fitWidth(fit, video!) / _fitWidth(target, video);
    });
    unawaited(
      _session.setVideoFit(target).catchError((Object _) => _saveFailed()),
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      setState(() {
        _snapping = false;
        _zoom = 1;
      });
    });
    unawaited(HapticFeedback.selectionClick());
    _say(target == VideoFit.crop ? tr('画面比例：裁切，双指捏合恢复') : tr('画面比例：自动'));
  }

  void _pressStart(LongPressStartDetails details, double width) {
    final x = details.localPosition.dx;
    if (x < width / 5 || x > width * 4 / 5) {
      if (!_session.boostLocked) _session.holdBoost();
      unawaited(HapticFeedback.selectionClick());
      setState(() {
        _holding = true;
        _heldIndex = _session.index;
        _lockArmed = false;
      });
    } else {
      unawaited(HapticFeedback.selectionClick());
      unawaited(_openSettings());
    }
  }

  void _pressMove(LongPressMoveUpdateDetails details) {
    if (!_holding) return;
    final height = MediaQuery.sizeOf(context).height;
    final armed =
        details.localOffsetFromOrigin.dy >= height / 3 ||
        details.globalPosition.dy >= height - _bars.bottom - _maskHeight;
    if (armed != _lockArmed) {
      unawaited(HapticFeedback.selectionClick());
      setState(() => _lockArmed = armed);
    }
  }

  void _pressEnd() {
    if (!_holding) return;
    if (_lockArmed) {
      _session.setBoostLocked(!_session.boostLocked);
    } else if (!_session.boostLocked) {
      _session.endBoost();
    }
    setState(() {
      _holding = false;
      _lockArmed = false;
    });
  }

  Future<void> _sheet(WidgetBuilder builder, {bool fitContent = false}) async {
    setState(() => _sheets++);
    try {
      await showPlayerSheet(
        context,
        builder,
        fitContent: fitContent,
        barrierColor: Colors.transparent,
      );
    } finally {
      if (mounted) setState(() => _sheets--);
    }
  }

  Future<void> _openSettings() => _sheet(
    (_) => PlaybackSettings(
      session: _session,
      onFailure: _saveFailed,
      onMiniWindow: widget.onMiniWindow,
    ),
  );

  Future<void> _openEpisodes() => _sheet(
    (_) => EpisodeSheet(
      session: _session,
      onSeason: (season) => unawaited(_playSeason(season)),
      canDownload:
          AppScope.of(context).repository.supportsDownloads &&
          widget.store.canDownload,
      onDownload: (indexes) => unawaited(
        downloadEpisodes(context, widget.store, _session.detail, [
          for (final index in indexes) _session.detail.episodes[index],
        ]),
      ),
    ),
  );

  Future<void> _playSeason(DramaSeason season) async {
    if (_session.switchingSeason) return;
    if (!await _session.playSeason(season) && mounted) {
      _say(tr('{0}切换失败，请稍后重试', [season.label]));
    }
  }

  void _saveFailed() {
    if (!mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(tr('播放偏好未能保存，请重试'))));
  }

  @override
  Widget build(BuildContext context) {
    final dark = playerTheme(context);
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: AppTheme.systemBars(Brightness.dark),
      child: Theme(
        data: dark,
        child: DesktopPlayerShortcuts(
          controller: _inputs,
          repeatSeek: false,
          child: PopScope(
            // 推荐刷剧流的竖屏全屏态（onExit 非空）自行处理返回，不能让系统
            // back 直接 pop 掉外层路由——那在刷剧流里会表现为「返回无效」。
            canPop: widget.onExit == null && !_session.locked,
            onPopInvokedWithResult: (didPop, _) {
              if (!didPop) _back();
            },
            child: Scaffold(
              backgroundColor: Colors.black,
              body: Stack(
                fit: StackFit.expand,
                children: [
                  Listener(
                    onPointerDown: _pointerDown,
                    onPointerMove: _pointerMove,
                    onPointerUp: _pointerUp,
                    onPointerCancel: _pointerUp,
                    child: NotificationListener<ScrollNotification>(
                      onNotification: _scrolled,
                      child: PageView.builder(
                        controller: _pages,
                        scrollDirection: Axis.vertical,
                        physics: widget.feedMode || _pinching || _session.locked
                            ? const NeverScrollableScrollPhysics()
                            : const _PagePhysics(),
                        itemCount: _session.detail.episodes.length,
                        itemBuilder: _page,
                      ),
                    ),
                  ),
                  IgnorePointer(
                    ignoring: _scrolling,
                    child: _controls(context),
                  ),
                  PlayerLockOverlay(
                    locked: _session.locked,
                    alignments: const [Alignment.topRight],
                    padding: EdgeInsets.only(
                      top: _bars.top + 6,
                      right: _bars.right + 12,
                    ),
                    onUnlock: _unlock,
                    onBlocked: () => _say(tr('已锁定，点击锁图标解锁')),
                  ),
                  // 手动上下滑切集、加载超过 3 秒仍出不来且菜单已隐藏时，
                  // 单独保留一个返回键。短暂加载不显示，避免闪现破坏画面。
                  // 不弹出整条菜单，但保证卡住时仍能退出。
                  // 非刷剧（feedMode 有自己的顶栏）、锁定、菜单可见时不显示。
                  if (!widget.feedMode)
                    Positioned(
                      top: _bars.top + 6,
                      left: _bars.left + 12,
                      child: IgnorePointer(
                        ignoring: !_showLoadingBack || _chromeShown || _session.locked,
                        child: AnimatedOpacity(
                          opacity:
                              _showLoadingBack &&
                                      !_chromeShown &&
                                      !_session.locked
                                  ? 1
                                  : 0,
                          duration: Motion.of(context, Motion.short),
                          child: Material(
                            color: const Color(0x66000000),
                            shape: const CircleBorder(),
                            clipBehavior: Clip.antiAlias,
                            child: IconButton(
                              onPressed: _back,
                              icon: const Icon(Icons.arrow_back_rounded),
                              color: Colors.white,
                              tooltip: tr('返回'),
                              style: IconButton.styleFrom(
                                fixedSize: const Size.square(44),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  IgnorePointer(
                    child: AnimatedOpacity(
                      opacity: _sheets > 0 ? 1 : 0,
                      duration: Motion.of(context, Motion.medium),
                      child: const ColoredBox(color: Colors.black54),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _page(BuildContext context, int index) {
    final session = _session;
    final current = index == session.index;
    final player = current
        ? session.player
        : index == session.standbyIndex
        ? session.standby
        : null;
    final waiting = player == null || current && session.loading;
    return PlayerPointerRegion(
      controller: _inputs,
      enabled: !_session.locked,
      child: Stack(
        fit: StackFit.expand,
        children: [
          if (!waiting)
            ClipRect(
              child: AnimatedScale(
                scale: _zoom,
                duration: _pinching || _snapping
                    ? Duration.zero
                    : Motion.of(context, Motion.medium),
                curve: Motion.standard,
                child: PlayerVideo(
                  key: ValueKey(player),
                  handle: widget.handle,
                  player: player,
                  fit: session.videoFit,
                ),
              ),
            ),
          FadePresence(
            duration: Motion.medium,
            // 推荐沉浸刷剧（feedMode）：加载时不弹「第N集」大字，只保留转圈。
            // 选集弹窗/横屏点播仍照常显示，互不影响。
            child: waiting
                ? Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      spacing: 16,
                      children: [
                        if (!widget.feedMode)
                          Text(
                            tr('第 {0} 集', [
                              session.detail.episodes[index].number,
                            ]),
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 22,
                              fontWeight: FontWeight.w800,
                            ),
                          ),
                        if (current) const CircularProgressIndicator(),
                      ],
                    ),
                  )
                : null,
          ),
          if (current) ...[
            DanmakuOverlay(
              key: const ValueKey('danmaku'),
              controller: session.danmaku,
              video: session.videoSize,
              fit: session.videoFit,
              style: session.danmakuStyle,
              topLimit: (session.videoSize?.aspectRatio ?? 0) > 1
                  ? math.max(_bars.top, MediaQuery.paddingOf(context).top) + 56
                  : null,
            ),
            SwipeControls(
              key: const ValueKey('gestures'),
              session: session,
              // 推荐刷剧流：禁用切集/亮度/音量/快进手势，只保留外层 PageView 上下切剧。
              enabled: !widget.feedMode && !_pinching && !_session.locked,
              levels: _session.store.playbackPreferences.swipeLevels,
              episodes: true,
              child: LayoutBuilder(
                builder: (context, constraints) => GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: _pinching || _session.locked
                      ? null
                      : widget.feedMode
                      ? _feedTap
                      : session.togglePlayback,
                  onLongPressStart: widget.feedMode || _pinching || _session.locked
                      ? null
                      : (details) => _pressStart(details, constraints.maxWidth),
                  onLongPressMoveUpdate:
                      widget.feedMode || _session.locked ? null : _pressMove,
                  onLongPressEnd:
                      widget.feedMode || _session.locked ? null : (_) => _pressEnd(),
                  onLongPressCancel:
                      widget.feedMode || _session.locked ? null : _pressEnd,
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  /// 推荐刷剧流的沉浸式控制层：右侧竖排动作按钮 + 底部剧集信息。
  /// 按钮从上到下：追剧、选集、全屏、弹幕、详情、设置。
  Widget _feedControls(BuildContext context) {
    final session = _session;
    final live = MediaQuery.paddingOf(context);
    final right = live.right;
    final bottom = live.bottom;
    final drama = session.detail.drama;
    final count = session.detail.episodes.length;
    return Stack(
      fit: StackFit.expand,
      children: [
        // 顶部渐变，保证标题可读。
        IgnorePointer(
          child: Align(
            alignment: Alignment.topCenter,
            child: _Shade(height: 150, top: true),
          ),
        ),
        // 底部渐变，保证剧名/简介可读。
        IgnorePointer(
          child: Align(
            alignment: Alignment.bottomCenter,
            child: _Shade(height: 320, top: false),
          ),
        ),
        // 暂停时的居中播放图标（与常规播放器同款），仅推荐刷剧流在此渲染。
        // IgnorePointer 保证点击穿透到下层手势区。
        Center(
          child: IgnorePointer(
            child: AnimatedOpacity(
              opacity: session.ready && session.paused ? 1 : 0,
              duration: Motion.of(context, Motion.short),
              curve: Motion.standard,
              child: AnimatedScale(
                scale: session.ready && session.paused ? 1 : .8,
                duration: Motion.of(context, Motion.short),
                curve: Motion.enter,
                child: Container(
                  width: 72,
                  height: 72,
                  decoration: BoxDecoration(
                    color: Colors.black.withValues(alpha: .35),
                    shape: BoxShape.circle,
                  ),
                  child: const Icon(
                    Icons.play_arrow_rounded,
                    size: 44,
                    color: Colors.white,
                  ),
                ),
              ),
            ),
          ),
        ),
        // 顶部「推荐 · 上滑换剧」由 RecommendPage 的统一顶栏提供，
        // 这里不再重复渲染，避免加载中/播放时出现两份。
        // 右侧竖排按钮。菜单项自身按显隐需求分别包裹 _chrome：
        // 常规菜单点屏显隐；横屏视频的全屏按钮常驻。
        Positioned(
          right: right + 10,
          bottom: bottom + 200,
          child: _feedActionRail(drama),
        ),
        // 底部剧集信息。dock 高约 62 + 底部间距，抬到其上避免遮挡。
        // 沉浸刷剧：剧名/简介/集数/进度条常驻显示，不随菜单一起隐藏，
        // 保证上下滑剧时信息连续可读；只有右侧常规菜单跟随点屏显隐。
        Positioned(
          left: live.left + 16,
          right: right + 76,
          bottom: bottom + 92,
          child: _feedInfo(drama, count),
        ),
      ],
    );
  }

  Widget _feedActionRail(Drama drama) {
    final session = _session;
    final colors = Theme.of(context).colorScheme;
    Widget action({
      required IconData icon,
      required String label,
      required VoidCallback onTap,
      IconData? activeIcon,
      bool active = false,
    }) {
      return Padding(
        padding: const EdgeInsets.only(bottom: 14),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Material(
              color: Colors.black.withValues(alpha: .42),
              shape: const CircleBorder(),
              clipBehavior: Clip.antiAlias,
              child: InkWell(
                onTap: () {
                  _wake();
                  onTap();
                },
                child: SizedBox(
                  width: 46,
                  height: 46,
                  child: Icon(
                    active && activeIcon != null ? activeIcon : icon,
                    color: active ? colors.primaryFixedDim : Colors.white,
                    size: 24,
                  ),
                ),
              ),
            ),
            const SizedBox(height: 4),
            Text(
              label,
              style: const TextStyle(
                color: Colors.white,
                fontSize: 11,
                shadows: [Shadow(color: Color(0x66000000), blurRadius: 2)],
              ),
            ),
          ],
        ),
      );
    }

    // 横屏视频：全屏按钮常驻显示（不随菜单点屏显隐）；
    // 竖屏视频：全屏按钮放进菜单，唤起菜单时显示、菜单收起时隐藏。
    final wideVideo = session.aspectKnown && session.aspectRatio >= 1;
    Widget fullscreenAction() => action(
      icon: Icons.fullscreen_rounded,
      label: tr('全屏'),
      onTap: () {
        final fullscreen = widget.onShortcutFullscreen ?? widget.onFullscreen;
        fullscreen?.call();
      },
    );

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        // 常规菜单（点屏呼出 / 自动收起），从上到下：
        // 设置、详情、弹幕、追剧、选集、全屏（竖屏时全屏在本菜单内）。
        // 整体仍受 _chrome 显隐控制。
        _chrome(
          Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              // 设置
              action(
                icon: Icons.tune_rounded,
                label: tr('设置'),
                onTap: () => unawaited(_openSettings()),
              ),
              // 详情（剧集详情页面）
              // 推荐流里推荐播放器正在播，打开详情时抑制「点开剧集直接播放」，
              // 否则详情页会再起一个播放器，与推荐播放器抢同一集。
              action(
                icon: Icons.info_outline_rounded,
                label: tr('详情'),
                onTap: () => unawaited(_openFeedDetail(drama)),
              ),
              // 弹幕
              action(
                icon: Icons.subtitles_off_rounded,
                activeIcon: Icons.subtitles_rounded,
                label: tr('弹幕'),
                active: session.danmakuEnabled,
                onTap: () => unawaited(session.toggleDanmaku()),
              ),
              // 追剧
              _FeedFollowAction(store: widget.store, drama: drama),
              const SizedBox(height: 14),
              // 选集
              action(
                icon: Icons.view_list_rounded,
                label: tr('选集'),
                onTap: () => unawaited(_openEpisodes()),
              ),
              // 竖屏视频：全屏按钮放在菜单内，随菜单一起点屏显隐。
              if (!wideVideo) fullscreenAction(),
            ],
          ),
        ),
        // 横屏视频：全屏按钮常驻显示（不随菜单隐藏，位于菜单列最下方）。
        // 竖屏视频的全屏按钮已在上面的菜单内渲染，这里不再重复。
        if (wideVideo) fullscreenAction(),
      ],
    );
  }

  Widget _feedInfo(Drama drama, int count) {
    final session = _session;
    final synopsis = drama.description.trim();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Row(
          children: [
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
              decoration: BoxDecoration(
                color: Theme.of(context).colorScheme.primary,
                borderRadius: BorderRadius.circular(4),
              ),
              child: Text(
                tr('精'),
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 11,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
            const SizedBox(width: 6),
            Text(
              '@${drama.source}',
              style: const TextStyle(color: Colors.white70, fontSize: 13),
            ),
          ],
        ),
        const SizedBox(height: 6),
        Text(
          drama.title,
          style: const TextStyle(
            color: Colors.white,
            fontSize: 18,
            fontWeight: FontWeight.w800,
            shadows: [Shadow(color: Color(0x66000000), blurRadius: 2)],
          ),
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
        ),
        const SizedBox(height: 4),
        Row(
          children: [
            const Icon(Icons.play_circle_outline, size: 15, color: Colors.white),
            const SizedBox(width: 4),
            Text(
              // 用 number 而非 label：label 本身已是「第 N 集」，直接套进
              // 「第 {0} 集」会变成「第 第 1 集 集」。命名分集退回用 label。
              session.episode.named
                  ? tr('{0} · 共 {1} 集', [session.episode.label, count])
                  : tr('第 {0} 集 · 共 {1} 集', [session.episode.number, count]),
              style: const TextStyle(color: Colors.white, fontSize: 13),
            ),
          ],
        ),
        if (synopsis.isNotEmpty) ...[
          const SizedBox(height: 6),
          Text(
            synopsis,
            style: const TextStyle(color: Colors.white70, fontSize: 12),
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
          ),
        ],
        // 简介下方的可拖动进度条（支持 seek），随底部信息一起上移不被遮挡。
        // 沉浸刷剧信息区常驻，进度条必须独立监听 position/buffer 流才会随播放
        // 推进；否则只有点屏触发整页 setState 时才跳到真实进度（看起来"不动"）。
        // active 恒为 true：不受 _chromeShown/_feedChromeVisible 菜单显隐影响。
        const SizedBox(height: 8),
        PlaybackProgressBuilder(
          player: session.player,
          active: true,
          builder: _progressBar,
        ),
      ],
    );
  }

  Widget _controls(BuildContext context) {
    if (widget.feedMode) return _feedControls(context);
    final session = _session;
    final live = MediaQuery.paddingOf(context);
    final padding = _bars = EdgeInsets.only(
      left: live.left,
      top: math.max(_bars.top, live.top),
      right: live.right,
      bottom: math.max(_bars.bottom, live.bottom),
    );
    final left = padding.left;
    final right = padding.right;
    final bottom = padding.bottom;
    final locked = session.boostLocked;
    _syncSystemBars();
    return Stack(
      fit: StackFit.expand,
      children: [
        _chrome(
          const IgnorePointer(
            child: Align(
              alignment: Alignment.topCenter,
              child: _Shade(height: 130, top: true),
            ),
          ),
        ),
        _chrome(
          const IgnorePointer(
            child: Align(
              alignment: Alignment.bottomCenter,
              child: _Shade(height: 220, top: false),
            ),
          ),
        ),
        Center(
          child: IgnorePointer(
            child: AnimatedOpacity(
              opacity: session.ready && session.paused ? 1 : 0,
              duration: Motion.of(context, Motion.short),
              curve: Motion.standard,
              child: AnimatedScale(
                scale: session.ready && session.paused ? 1 : .8,
                duration: Motion.of(context, Motion.short),
                curve: Motion.enter,
                child: Container(
                  width: 72,
                  height: 72,
                  decoration: BoxDecoration(
                    color: Colors.black.withValues(alpha: .35),
                    shape: BoxShape.circle,
                  ),
                  child: Icon(
                    Icons.play_arrow_rounded,
                    size: 44,
                    color: Colors.white.withValues(alpha: .9),
                  ),
                ),
              ),
            ),
          ),
        ),
        FadePresence(
          duration: Motion.medium,
          child: session.ready && session.stalled
              ? const IgnorePointer(
                  child: Center(child: CircularProgressIndicator()),
                )
              : null,
        ),
        FadePresence(
          duration: Motion.medium,
          child: switch (session.error) {
            final error? => PlaybackFailure(session: session, error: error),
            null => null,
          },
        ),
        if (bottom > 0)
          Positioned(
            key: const ValueKey('system-gesture-guard'),
            left: 0,
            right: 0,
            bottom: 0,
            height: bottom,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: session.locked ? null : session.togglePlayback,
              onVerticalDragStart: session.locked ? null : (_) {},
            ),
          ),
        Positioned(
          key: const ValueKey('header'),
          left: left + 4,
          right: right + 12,
          top: padding.top,
          height: 56,
          child: _chrome(_header()),
        ),
        Positioned(
          left: left,
          right: right,
          bottom: bottom + 140,
          child: FadePresence(
            scaleFrom: .9,
            child: _dragging
                ? IgnorePointer(
                    child: Center(child: _seekBubble(_seekValue ?? 0)),
                  )
                : null,
          ),
        ),
        Positioned(
          key: const ValueKey('progress'),
          left: left + 16,
          right: right + 16,
          bottom: bottom + 60,
          height: 32,
          child: _chrome(_progress(context)),
        ),
        Positioned(
          key: const ValueKey('episodes'),
          left: left + 16,
          right: right + (widget.onFullscreen == null ? 16 : 68),
          bottom: bottom + 16,
          height: 44,
          child: _chrome(_episodeStrip()),
        ),
        if (widget.onFullscreen case final onFullscreen?)
          Positioned(
            key: const ValueKey('fullscreen'),
            right: right + 16,
            bottom: bottom + 16,
            width: 44,
            height: 44,
            child: _chrome(
              IconButton(
                onPressed: () {
                  setState(_wake);
                  onFullscreen();
                },
                icon: const Icon(Icons.fullscreen_rounded),
                color: Colors.white,
                tooltip: tr('全屏'),
                style: IconButton.styleFrom(
                  backgroundColor: Colors.white.withValues(alpha: .14),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(12),
                  ),
                ),
              ),
            ),
          ),
        Positioned(
          left: left,
          right: right,
          top: padding.top + 76,
          child: FadePresence(
            child: _holding
                ? IgnorePointer(child: Center(child: _boostBadge()))
                : null,
          ),
        ),
        if (_holding) ...[
          Positioned(
            left: 0,
            right: 0,
            bottom: 0,
            height: bottom + _maskHeight,
            child: IgnorePointer(
              child: ColoredBox(
                color: Colors.black,
                child: Padding(
                  padding: EdgeInsets.only(bottom: bottom),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    spacing: 8,
                    children: [
                      Icon(
                        !_lockArmed
                            ? Icons.fast_forward_rounded
                            : locked
                            ? Icons.lock_open_rounded
                            : Icons.lock_rounded,
                        size: 20,
                        color: Colors.white,
                      ),
                      Text(
                        tr(
                          switch ((_lockArmed, locked)) {
                            (true, true) => '松手取消 {0}',
                            (true, false) => '松手锁定 {0}',
                            (false, true) => '下滑松手取消 {0}',
                            (false, false) => '下滑松手锁定 {0}',
                          },
                          [session.store.playbackPreferences.boostLabel],
                        ),
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 15,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ],
        FadePresence(
          child: _hint.isEmpty
              ? null
              : IgnorePointer(
                  child: Align(
                    alignment: const Alignment(0, -.5),
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 10,
                      ),
                      decoration: BoxDecoration(
                        color: Colors.black.withValues(alpha: .72),
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: Text(
                        _hint,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 14,
                        ),
                      ),
                    ),
                  ),
                ),
        ),
        if (session.saveWarning case final warning?)
          Positioned(
            top: padding.top + 64,
            left: left + 12,
            right: right + 12,
            child: Material(
              color: const Color(0xE6322424),
              borderRadius: BorderRadius.circular(10),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(14, 4, 4, 4),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        warning,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 13,
                        ),
                      ),
                    ),
                    TextButton(
                      onPressed: session.saveProgress,
                      child: Text(tr('重试保存')),
                    ),
                  ],
                ),
              ),
            ),
          ),
      ],
    );
  }

  /// 返回：推荐刷剧流的竖屏全屏态由 onExit 负责回到刷剧流，
  /// 其余场景沿用默认 Navigator.maybePop。锁定时不退出。
  void _back() {
    if (_session.locked) {
      _say(tr('已锁定，点屏幕显示锁图标'));
      return;
    }
    final onExit = widget.onExit;
    if (onExit != null) {
      onExit();
      return;
    }
    unawaited(Navigator.maybePop(context));
  }

  Widget _header() {
    final session = _session;
    const shadow = [Shadow(color: Color(0x66000000), blurRadius: 2)];
    return Row(
      spacing: 2,
      children: [
        IconButton(
          onPressed: _back,
          icon: const Icon(Icons.arrow_back_rounded),
          color: Colors.white,
          tooltip: tr('返回'),
          style: IconButton.styleFrom(fixedSize: const Size.square(48)),
        ),
        if (PlayerHomeButton.available(context)) const PlayerHomeButton(),
        Expanded(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                session.detail.drama.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 16,
                  fontWeight: FontWeight.w700,
                  shadows: shadow,
                ),
              ),
              Text(
                session.episode.label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: Colors.white.withValues(alpha: .78),
                  fontSize: 12,
                  shadows: shadow,
                ),
              ),
            ],
          ),
        ),
        if (session.preferences.actionButton == PlayerActionButton.pip)
          if (widget.onMiniWindow case final mini?)
            IconButton(
              onPressed: mini,
              icon: const Icon(Icons.picture_in_picture_alt_rounded),
              color: Colors.white,
              tooltip: tr('画中画'),
              style: IconButton.styleFrom(fixedSize: const Size.square(48)),
            ),
        if (session.preferences.actionButton == PlayerActionButton.cast)
          IconButton(
            onPressed: () => unawaited(startCast(context, session)),
            icon: const Icon(Icons.cast_rounded),
            color: Colors.white,
            tooltip: tr('投屏'),
            style: IconButton.styleFrom(fixedSize: const Size.square(48)),
          ),
        FollowIcon(
          store: widget.store,
          drama: session.detail.drama,
          color: Colors.white,
          activeColor: Theme.of(context).colorScheme.primaryFixedDim,
        ),
        if (!desktopPlatform) PlayerLockButton(locked: false, onPressed: _lock),
      ],
    );
  }

  Widget _seekBubble(double value) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
    decoration: BoxDecoration(
      color: Colors.black.withValues(alpha: .5),
      borderRadius: BorderRadius.circular(12),
    ),
    child: Text.rich(
      TextSpan(
        text: formatClock(Duration(milliseconds: value.round())),
        children: [
          TextSpan(
            text: ' / ${formatClock(_session.player.state.duration)}',
            style: TextStyle(color: Colors.white.withValues(alpha: .6)),
          ),
        ],
      ),
      style: const TextStyle(
        color: Colors.white,
        fontSize: 22,
        fontWeight: FontWeight.w700,
        fontFeatures: [FontFeature.tabularFigures()],
      ),
    ),
  );

  Widget _progress(BuildContext context) => PlaybackProgressBuilder(
    player: _session.player,
    active: _chromeShown,
    builder: _progressBar,
  );

  Widget _progressBar(BuildContext context) {
    final session = _session;
    final state = session.player.state;
    final duration = state.duration;
    final seekable = session.ready && duration > Duration.zero;
    final max = duration.inMilliseconds > 0
        ? duration.inMilliseconds.toDouble()
        : 1.0;
    final position = (_seekValue ?? state.position.inMilliseconds.toDouble())
        .clamp(0.0, max);
    final dragging = _dragging;
    final colors = Theme.of(context).colorScheme;
    return SliderTheme(
      data: SliderTheme.of(context).copyWith(
        trackHeight: dragging ? 6 : 3,
        padding: EdgeInsets.zero,
        activeTrackColor: colors.primary,
        thumbColor: colors.primary,
        inactiveTrackColor: Colors.white.withValues(alpha: .25),
        secondaryActiveTrackColor: Colors.white.withValues(alpha: .4),
        thumbShape: RoundSliderThumbShape(
          enabledThumbRadius: dragging ? 10 : 6,
        ),
        overlayShape: SliderComponentShape.noOverlay,
        trackShape: const RoundedRectSliderTrackShape(),
      ),
      child: ContainedSlider(
        slider: Slider(
          value: position,
          max: max,
          secondaryTrackValue: state.buffer.inMilliseconds.toDouble().clamp(
            0.0,
            max,
          ),
          semanticFormatterCallback: (value) =>
              formatClock(Duration(milliseconds: value.round())),
          onChangeStart: seekable
              ? (value) {
                  _seekTimer?.cancel();
                  _seekTarget = null;
                  setState(() {
                    _dragging = true;
                    _seekValue = value;
                  });
                }
              : null,
          onChanged: seekable
              ? (value) => setState(() => _seekValue = value)
              : null,
          onChangeEnd: (value) {
            _dragging = false;
            _wake();
            if (seekable) {
              _seekTarget = value;
              _seekTimer?.cancel();
              _seekTimer = Timer(const Duration(seconds: 2), () {
                if (mounted) setState(_endSeek);
              });
              unawaited(session.seekTo(Duration(milliseconds: value.round())));
              setState(() {});
            } else {
              setState(_endSeek);
            }
          },
        ),
      ),
    );
  }

  Widget _episodeStrip() {
    final drama = _session.detail.drama;
    final count = _session.detail.episodes.length;
    final status = _status(drama);
    return Material(
      color: Colors.white.withValues(alpha: .14),
      borderRadius: BorderRadius.circular(12),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: _openEpisodes,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 0, 12, 0),
          child: Row(
            spacing: 8,
            children: [
              const Icon(
                Icons.view_list_rounded,
                size: 18,
                color: Colors.white,
              ),
              Text(
                tr('选集'),
                style: TextStyle(
                  color: Colors.white,
                  fontSize: 14,
                  fontWeight: FontWeight.w600,
                ),
              ),
              Expanded(
                child: Text(
                  tr('· {0}共 {1} 集', [status, count]),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: Colors.white.withValues(alpha: .72),
                    fontSize: 14,
                  ),
                ),
              ),
              const Icon(
                Icons.keyboard_arrow_up_rounded,
                size: 20,
                color: Colors.white,
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _boostBadge() => Container(
    height: 32,
    padding: const EdgeInsets.symmetric(horizontal: 14),
    decoration: BoxDecoration(
      color: Colors.black.withValues(alpha: .5),
      borderRadius: BorderRadius.circular(16),
    ),
    child: Row(
      mainAxisSize: MainAxisSize.min,
      spacing: 6,
      children: [
        const Icon(Icons.fast_forward_rounded, size: 16, color: Colors.white),
        Text(
          tr('{0}播放中', [_session.store.playbackPreferences.boostLabel]),
          style: const TextStyle(
            color: Colors.white,
            fontSize: 14,
            fontWeight: FontWeight.w600,
          ),
        ),
      ],
    ),
  );
}

class _PagePhysics extends BouncingScrollPhysics {
  const _PagePhysics({super.parent});

  @override
  _PagePhysics applyTo(ScrollPhysics? ancestor) =>
      _PagePhysics(parent: buildParent(ancestor));

  @override
  SpringDescription get spring =>
      SpringDescription.withDampingRatio(mass: .5, stiffness: 400, ratio: 1);
}

/// 推荐流右侧竖排的「追剧」按钮，带已追剧状态与文字标签。
class _FeedFollowAction extends StatelessWidget {
  const _FeedFollowAction({required this.store, required this.drama});
  final LocalStore store;
  final Drama drama;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: store,
    builder: (context, _) {
      final followed = store.isFavorite(drama.id);
      final colors = Theme.of(context).colorScheme;
      return Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Material(
            color: Colors.black.withValues(alpha: .42),
            shape: const CircleBorder(),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              onTap: () => store.toggleFavorite(drama).catchError((Object _) {}),
              child: SizedBox(
                width: 46,
                height: 46,
                child: Icon(
                  followed ? Icons.bookmark_rounded : Icons.bookmark_add_outlined,
                  color: followed ? colors.primaryFixedDim : Colors.white,
                  size: 24,
                ),
              ),
            ),
          ),
          const SizedBox(height: 4),
          Text(
            followed ? tr('已追剧') : tr('追剧'),
            style: const TextStyle(
              color: Colors.white,
              fontSize: 11,
              shadows: [Shadow(color: Color(0x66000000), blurRadius: 2)],
            ),
          ),
        ],
      );
    },
  );
}

class _Shade extends StatelessWidget {
  const _Shade({required this.height, required this.top});
  final double height;
  final bool top;

  @override
  Widget build(BuildContext context) => SizedBox(
    width: double.infinity,
    height: height,
    child: DecoratedBox(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: top ? Alignment.topCenter : Alignment.bottomCenter,
          end: top ? Alignment.bottomCenter : Alignment.topCenter,
          colors: [
            Color(top ? 0x8C000000 : 0xA6000000),
            const Color(0x00000000),
          ],
        ),
      ),
    ),
  );
}

class EpisodeSheet extends StatefulWidget {
  const EpisodeSheet({
    super.key,
    required this.session,
    required this.onSeason,
    required this.canDownload,
    required this.onDownload,
  });
  final PlaybackSession session;
  final ValueChanged<DramaSeason> onSeason;
  final bool canDownload;
  final ValueChanged<List<int>> onDownload;

  @override
  State<EpisodeSheet> createState() => _EpisodeSheetState();
}

class _EpisodeSheetState extends State<EpisodeSheet> {
  static const _segmentSize = 30;
  final _selected = <int>{};
  bool _selecting = false;
  int _segment = 0;

  PlaybackSession get _session => widget.session;

  void _select(bool selecting) => setState(() {
    _selecting = selecting;
    _selected.clear();
    _segment = 0;
  });

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: _session,
    builder: (context, _) {
      final allEpisodes = _session.detail.episodes;
      final segmentCount = math.max(
      1,
      (allEpisodes.length / _segmentSize).ceil(),
    );
    final seg = _segment.clamp(0, segmentCount - 1);
    final segmentStart = seg * _segmentSize;
    final segmentEnd = math.min(
      segmentStart + _segmentSize,
      allEpisodes.length,
    );
    final episodes = _selecting
        ? allEpisodes
        : allEpisodes.sublist(segmentStart, segmentEnd);
    final offset = _selecting ? 0 : segmentStart;
    final current =
        _session.index >= offset && _session.index < offset + episodes.length
        ? _session.index - offset
        : -1;
    final all = _selected.length == allEpisodes.length;
    return PopScope(
      canPop: !_selecting,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _select(false);
      },
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SheetHeader(
            children: _selecting
                ? [
                    Expanded(
                      child: Text(
                        tr('已选 {0} 集', [_selected.length]),
                        style: sheetTitle,
                      ),
                    ),
                    TextButton(
                      onPressed: () => _select(false),
                      child: Text(tr('取消')),
                    ),
                    TextButton(
                      onPressed: () => setState(() {
                        all
                            ? _selected.clear()
                            : _selected.addAll(
                                List.generate(allEpisodes.length, (i) => i),
                              );
                      }),
                      child: Text(all ? tr('取消全选') : tr('全选')),
                    ),
                    FilledButton(
                      onPressed: _selected.isEmpty
                          ? null
                          : () {
                              final indexes = _selected.toList()..sort();
                              Navigator.pop(context);
                              widget.onDownload(indexes);
                            },
                      child: Text(tr('下载')),
                    ),
                  ]
                : [
                    Expanded(child: Text(tr('选集'), style: sheetTitle)),
                    if (widget.canDownload)
                      IconButton(
                        onPressed: () => _select(true),
                        icon: const Icon(Icons.download_rounded),
                        tooltip: tr('下载选集'),
                      ),
                    IconButton(
                      onPressed: () => Navigator.pop(context),
                      icon: const Icon(Icons.close_rounded),
                      tooltip: tr('关闭'),
                    ),
                  ],
          ),
          Expanded(
            child: EpisodeGrid(
              header: !_selecting
                  ? _layerHeader(
                      context,
                      _session.detail.seasons,
                      _session.detail.episodes,
                    )
                  : null,
              episodes: episodes,
              current: current,
              selecting: _selecting,
              selected: _selected,
              touch: true,
              onSelectionChanged: () => setState(() {}),
              onPick: (index) {
                Navigator.pop(context);
                final real = offset + index;
                if (real != _session.index) {
                  unawaited(_session.play(real));
                }
              },
            ),
          ),
        ],
      ),
    );
    },
  );

  /// 集数网格上方两层标签：第一层季切换，第二层每 30 集一段。
  Widget? _layerHeader(
    BuildContext context,
    List<DramaSeason> seasons,
    List<Episode> allEpisodes,
  ) {
    final hasSeasons = seasons.isNotEmpty;
    final segments = (allEpisodes.length / _segmentSize).ceil();
    if (!hasSeasons && segments <= 1) return null;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (hasSeasons)
            _chipRow([
              for (final season in seasons)
                _LayerChip(
                  label: season.label,
                  selected: season.drama.id == _session.detail.drama.id,
                  onTap: () {
                    if (_segment != 0) _segment = 0;
                    widget.onSeason(season);
                  },
                ),
            ]),
          if (segments > 1) ...[
            const SizedBox(height: 6),
            _chipRow([
              for (var i = 0; i < segments; i++)
                _LayerChip(
                  label: _segmentLabel(i, allEpisodes.length),
                  selected: i == _segment.clamp(0, segments - 1),
                  onTap: () => setState(() => _segment = i),
                ),
            ]),
          ],
        ],
      ),
    );
  }

  String _segmentLabel(int index, int total) {
    final start = index * _segmentSize + 1;
    final end = math.min((index + 1) * _segmentSize, total);
    return '$start-$end';
  }

  Widget _chipRow(List<Widget> chips) => SingleChildScrollView(
    scrollDirection: Axis.horizontal,
    child: Row(spacing: 8, children: chips),
  );
}

class _LayerChip extends StatelessWidget {
  const _LayerChip({
    required this.label,
    required this.selected,
    required this.onTap,
  });
  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return ChoiceChip(
      label: Text(label),
      selected: selected,
      showCheckmark: false,
      visualDensity: VisualDensity.compact,
      selectedColor: colors.secondaryContainer,
      labelStyle: TextStyle(
        fontSize: 13,
        fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
        color: selected ? colors.onSecondaryContainer : colors.onSurfaceVariant,
      ),
      onSelected: (_) => onTap(),
    );
  }
}

class SeasonSheet extends StatelessWidget {
  const SeasonSheet({super.key, required this.session, required this.onSeason});
  final PlaybackSession session;
  final ValueChanged<DramaSeason> onSeason;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final seasons = session.detail.seasons;
    final playing = session.detail.drama.id;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SheetHeader(
          children: [
            Expanded(child: Text(tr('选择季'), style: sheetTitle)),
            IconButton(
              onPressed: () => Navigator.pop(context),
              icon: const Icon(Icons.close_rounded),
              tooltip: tr('关闭'),
            ),
          ],
        ),
        Flexible(
          child: SafeArea(
            top: false,
            child: GridView.builder(
              shrinkWrap: true,
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
              itemCount: seasons.length,
              gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
                maxCrossAxisExtent: 120,
                mainAxisExtent: 48,
                mainAxisSpacing: 8,
                crossAxisSpacing: 8,
              ),
              itemBuilder: (context, index) {
                final season = seasons[index];
                final current = season.drama.id == playing;
                return Material(
                  color: current
                      ? colors.primaryContainer
                      : colors.surfaceContainerHighest.withValues(alpha: .55),
                  borderRadius: BorderRadius.circular(14),
                  clipBehavior: Clip.antiAlias,
                  child: InkWell(
                    onTap: current
                        ? null
                        : () {
                            onSeason(season);
                            Navigator.pop(context);
                          },
                    child: Center(
                      child: Text(
                        season.label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.w700,
                          color: current
                              ? colors.onPrimaryContainer
                              : colors.onSurface,
                        ),
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
        ),
      ],
    );
  }
}
