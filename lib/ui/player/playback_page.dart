import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';

import '../../app_device.dart';
import '../../app_language.dart';
import '../../local_store.dart';
import '../../picture_in_picture.dart';
import '../../playback_session.dart';
import '../../volume_keys_hud.dart';
import '../app_scope.dart';
import 'audio_player_page.dart';
import 'landscape_player_page.dart';
import 'mini_player.dart';
import 'playback_handle.dart';
import 'player_page.dart';
import 'portrait_player_page.dart';
import 'television_player_page.dart';
import 'window_fullscreen.dart';

class PlaybackPage extends StatefulWidget {
  const PlaybackPage({
    super.key,
    required this.store,
    required this.handle,
    this.feedMode = false,
  });
  final LocalStore store;
  final PlaybackHandle handle;

  /// 推荐刷剧流内嵌：禁用竖屏播放器内部的切集滑动，让上滑手势换剧。
  final bool feedMode;

  @override
  State<PlaybackPage> createState() => _PlaybackPageState();
}

class _PlaybackPageState extends State<PlaybackPage> {
  final _padFullscreen = ValueNotifier(false);
  bool _windowFullscreen = false;

  /// 推荐流点全屏后临时置 true，脱离刷剧 UI 走标准播放器；退出时复位。
  bool _feedFullscreen = false;

  /// 推荐全屏态当前使用的播放器方向：true=横屏全屏，false=竖屏样式。
  /// 进入全屏时按资源方向锁定快照，避免宽高比变化导致来回切换；
  /// 横屏视频开启「竖屏样式」后先以竖屏样式显示，点选集旁全屏按钮才切到这里。
  bool _feedFullscreenWide = false;
  final _pageScope = FocusScopeNode(debugLabel: 'playbackPage');
  final _pip = PictureInPicture.instance;
  late bool _wideVideo = _measure();
  late bool _audio = _session.audio;
  MediaQueryData? _media;
  bool _shown = false;
  bool _locked = false;
  Player? _bound;
  StreamSubscription<bool>? _playing;
  // 系统画中画需要 mpv 的真实播放位置校准点播 timeRange（换集/seek 后）。
  // 单独监听 position，只喂画中画时间轴，不触发整页 setState。
  StreamSubscription<Duration>? _pipPosition;
  // 推荐刷剧：本集播放完成由 session 的回调钩子驱动进全屏（见 _feedEpisodeComplete），
  // 不再单独监听 stream.completed，避免与 session 的自动切下一集竞态。

  PlaybackSession get _session => widget.handle.session;

  bool _measure() =>
      _session.aspectKnown && _session.aspectRatio >= 1 && !_session.audio;

  bool get _television =>
      AppScope.formFactorOf(context) == FormFactor.television;

  @override
  void initState() {
    super.initState();
    unawaited(VolumeKeysHud.instance.setPlayerMode(true, hudEnabled: true));
    _session.addListener(_changed);
    _padFullscreen.addListener(_padFullscreenChanged);
    _pip.addListener(_pipChanged);
    _pip.onAction = _action;
    // 推荐刷剧：注入本集播完回调，由 session 在真正播完时调用进全屏，
    // 与 session 的自动切下一集在同一处决策，消除双监听竞态。
    _session.onFeedEpisodeComplete = _feedEpisodeComplete;
    _session.onFeedSingleEpisodeComplete = _feedSingleEpisodeComplete;
    _bind();
    WidgetsBinding.instance.addPostFrameCallback((_) => _sync());
  }

  @override
  void dispose() {
    if (widget.feedMode && _feedFullscreen) {
      recommendFullscreen.value = false;
    }
    unawaited(VolumeKeysHud.instance.setPlayerMode(false, hudEnabled: true));
    _session.removeListener(_changed);
    _pip.removeListener(_pipChanged);
    if (_pip.onAction == _action) _pip.onAction = null;
    _pip.clear();
    if (_pip.window) unawaited(_restore());
    unawaited(_playing?.cancel());
    unawaited(_pipPosition?.cancel());
    if (identical(_session.onFeedEpisodeComplete, _feedEpisodeComplete)) {
      _session.onFeedEpisodeComplete = null;
    }
    if (identical(
      _session.onFeedSingleEpisodeComplete,
      _feedSingleEpisodeComplete,
    )) {
      _session.onFeedSingleEpisodeComplete = null;
    }
    _pageScope.dispose();
    if (_padFullscreen.value) _applyPadFullscreen(false);
    _padFullscreen.dispose();
    unawaited(AppDevice.resetBrightness());
    widget.handle.dispose();
    super.dispose();
  }

  void _changed() {
    _bind();
    _sync();
    final wide = _measure();
    final audio = _session.audio;
    if (wide != _wideVideo || audio != _audio) {
      setState(() {
        _wideVideo = wide;
        _audio = audio;
      });
    }
    if (_session.locked != _locked) {
      _locked = _session.locked;
      _holdOrientation(_locked);
    }
  }

  void _holdOrientation(bool locked) {
    if (desktopPlatform) return;
    if (!locked) {
      unawaited(AppDevice.releaseHeldOrientation());
      return;
    }
    final landscape =
        (_media ?? MediaQuery.of(context)).orientation == Orientation.landscape;
    unawaited(AppDevice.holdOrientation(landscape: landscape));
  }

  void _bind() {
    final player = _session.player;
    if (identical(player, _bound)) return;
    _bound = player;
    unawaited(_playing?.cancel());
    unawaited(_pipPosition?.cancel());
    _playing = player.stream.playing.listen((_) => _sync());
    // position 变化只喂画中画时间轴，_pip.update 内部按 0.5 秒去重，
    // 不会产生高频原生通信；不触发整页 setState。
    _pipPosition = player.stream.position.listen((_) => _syncPipPosition());
  }

  /// 推荐刷剧本集进度条跑完的回调（由 session._completed 在刷剧态调用）。
  /// 这里只负责进全屏（竖屏样式）；切下一集由 session 在回调返回后继续处理。
  /// 进全屏后 session 切 feedMode=false，本回调不再触发；_feedFullscreen
  /// 进一步挡住重复进入。强制竖屏样式：横屏视频也按竖屏样式全屏。
  void _feedEpisodeComplete() {
    if (_feedFullscreen || !widget.feedMode || !mounted) return;
    _enterFeedFullscreen(forcePortraitStyle: true);
  }

  /// 推荐刷剧「本剧只有一集」播完的回调（由 session._completed 在刷剧态调用）。
  /// 不进全屏，改为向 RecommendPage 发信号上滑换下一部剧。
  void _feedSingleEpisodeComplete() {
    if (!widget.feedMode || !mounted) return;
    recommendAdvanceDrama.value++;
  }

  /// 仅把播放状态与真实位置同步给系统画中画（点播 timeRange 基准）。
  void _syncPipPosition() {
    if (!mounted) return;
    final session = _session;
    final iosVideo =
        Platform.isIOS &&
        !session.audio &&
        (session.ready && session.aspectKnown || _pip.active);
    if (!iosVideo) return;
    _pip.update(
      aspectRatio: session.aspectRatio,
      playing: session.player.state.playing,
      hasPrevious: session.hasPrevious,
      hasNext: session.hasNextOrSeason,
      iosPlayer: session.player,
      // autoEnter 只反映「用户是否选了自动画中画模式」，绝不含 playing：
      // 换集/暂停瞬间 playing=false 会把 autoEnter 同步成 false，原生据此误摘
      // 视频源 layer，导致自动画中画时灵时不灵。偏好是稳定值，不受播放状态波动。
      autoEnter:
          !_television &&
          !_audio &&
          // 推荐刷剧流「未进全屏」时不自动画中画：切剧/切 tab 频繁会打断沉浸。
          // 进入全屏后等同常规播放器，继承用户当前的画中画/后台/暂停模式偏好。
          (!widget.feedMode || _feedFullscreen) &&
          widget.store.playbackPreferences.autoPictureInPicture &&
          // 后台播放与自动画中画互斥：选了后台播放就绝不自动进画中画。
          !widget.store.playbackPreferences.backgroundPlayback,
      duration: session.player.state.duration,
      position: session.player.state.position,
    );
  }

  void _sync() {
    if (!mounted) return;
    final session = _session;
    final playing = session.player.state.playing;
    final iosVideo =
        Platform.isIOS &&
        !session.audio &&
        (session.ready && session.aspectKnown || _pip.active);
    _pip.update(
      aspectRatio: session.aspectRatio,
      playing: playing,
      hasPrevious: session.hasPrevious,
      hasNext: session.hasNextOrSeason,
      iosPlayer: iosVideo ? session.player : null,
      // autoEnter 只反映「用户是否选了自动画中画模式」，绝不含 playing：
      // 换集/暂停瞬间 playing=false 会把 autoEnter 同步成 false，原生据此误摘
      // 视频源 layer，导致自动画中画时灵时不灵。偏好是稳定值，不受播放状态波动。
      autoEnter:
          !_television &&
          !_audio &&
          // 推荐刷剧流「未进全屏」时不自动画中画：切剧/切 tab 频繁会打断沉浸。
          // 进入全屏后等同常规播放器，继承用户当前的画中画/后台/暂停模式偏好。
          (!widget.feedMode || _feedFullscreen) &&
          widget.store.playbackPreferences.autoPictureInPicture &&
          // 后台播放与自动画中画互斥：选了后台播放就绝不自动进画中画。
          !widget.store.playbackPreferences.backgroundPlayback,
      duration: session.player.state.duration,
      position: session.player.state.position,
    );
    _pip.resize(session.aspectRatio);
  }

  void _pipChanged() {
    if (!mounted) return;
    final shown = _pip.shown;
    if (shown && !_shown) _closeRoutesAbove();
    if (!shown && _shown) _pageScope.requestFocus();
    _shown = shown;
    if (!_television) {
      _session.setForeground(
        playerVisible(WidgetsBinding.instance.lifecycleState),
      );
    }
    _sync();
    setState(() {});
  }

  void _closeRoutesAbove() {
    final route = ModalRoute.of(context);
    if (route == null || route.isCurrent) return;
    Navigator.of(context).popUntil((other) => other == route);
  }

  void _action(String action, [double? seconds]) {
    switch (action) {
      case 'play':
        // 画中画点播放用明确目标：音频打断后底层播放态可能陈旧为 true，
        // 旧守卫会吞掉 play；togglePlayback(wantPlaying: true) 幂等确保播放。
        _session.togglePlayback(wantPlaying: true);
      case 'pause':
        _session.togglePlayback(wantPlaying: false);
      case 'toggle':
        _session.togglePlayback();
      case 'previous':
        unawaited(_session.previous());
      case 'next':
        unawaited(_session.next());
      case 'seek':
        // 系统画中画快进/快退按钮：按系统给的秒数相对跳转。
        if (seconds != null) _session.seekBy(seconds.round());
      case 'restore':
        // 画中画点「返回全屏」：自动解除播放器应用内锁屏（不是系统锁屏）。
        _session.setLocked(false);
    }
  }

  Future<void> _enterMini() async {
    _closeRoutesAbove();
    _session.setLocked(false);
    await _pip.enter(_session.aspectRatio, frame: widget.store.miniWindow);
  }

  Future<void> _restore() async {
    final frame = await _pip.exit();
    if (frame != null) {
      unawaited(widget.store.setMiniWindow(frame).catchError((Object _) {}));
    }
  }

  Future<void> _close() async {
    await _restore();
    if (mounted) Navigator.pop(context);
  }

  void _padFullscreenChanged() {
    _applyPadFullscreen(_padFullscreen.value);
    setState(() {});
  }

  void _applyPadFullscreen(bool full) {
    if (desktopPlatform) {
      unawaited(setWindowFullScreen(full));
      return;
    }
    unawaited(
      AppDevice.setPlayerOrientation(
        full ? PlayerOrientation.lockedLandscape : PlayerOrientation.auto,
      ),
    );
    unawaited(
      SystemChrome.setEnabledSystemUIMode(
        full ? SystemUiMode.immersiveSticky : SystemUiMode.edgeToEdge,
      ).catchError((Object _) {}),
    );
  }

  @override
  Widget build(BuildContext context) {
    final live = MediaQuery.of(context);
    final ios = Platform.isIOS;
    final shown = ios
        ? _pip.systemWindowActive
        : _pip.shown || _pip.leaving && live.size != _media?.size;
    if (!shown || _media == null) _media = live;
    return Stack(
      fit: StackFit.expand,
      children: [
        FocusScope(
          node: _pageScope,
          autofocus: true,
          descendantsAreFocusable: !ios || !shown,
          child: Offstage(
            offstage: shown,
            child: MediaQuery(
              data: _media!,
              child: Builder(builder: _page),
            ),
          ),
        ),
        if (ios && shown)
          Scaffold(
            body: Center(
              child: OutlinedButton(
                onPressed: () => unawaited(_enterMini()),
                child: Text(tr('返回播放器')),
              ),
            ),
          )
        else if (shown)
          _pip.window
              ? MiniWindowView(
                  handle: widget.handle,
                  onRestore: () => unawaited(_restore()),
                  onClose: () => unawaited(_close()),
                )
              : PictureInPictureView(handle: widget.handle),
      ],
    );
  }

  /// 推荐流里点全屏：按资源方向进入对应的常规播放器。
  /// 横屏资源→标准横屏播放器，竖屏资源→常规竖屏播放器，两者都锁相应方向。
  /// 例外：开启「横屏视频也使用竖屏样式」时，横屏资源也先进竖屏样式播放器，
  /// 由选集旁的全屏按钮切换横屏全屏，与常规点播完全一致。
  /// 同时把当前剧纳入观看历史：点进全屏视为开始「认真看」这部剧。
  void _enterFeedFullscreen({bool forcePortraitStyle = false}) {
    if (_feedFullscreen) return;
    // 竖屏样式偏好对推荐全屏态同样生效（与常规点播条件一致：仅竖屏朝向时）。
    // forcePortraitStyle：播完自动进全屏时强制竖屏样式，横屏视频也按竖屏样式显示。
    final portraitStyle =
        forcePortraitStyle ||
        (widget.store.playbackPreferences.portraitStyleForWide &&
            MediaQuery.orientationOf(context) == Orientation.portrait);
    final wide = _wideVideo && !portraitStyle;
    setState(() {
      _feedFullscreen = true;
      _feedFullscreenWide = wide;
    });
    recommendFullscreen.value = true;
    unawaited(_session.beginHistoryRecording());
    // 全屏态等同常规点播：本剧下一集尽早预开、长视频缓冲给本剧。
    // 推荐流的「下一剧」预热缓存由 RecommendPage 独立持有，不受影响，
    // 退出全屏后继续丝滑刷剧。
    _session.setFeedMode(false);
    unawaited(
      AppDevice.setPlayerOrientation(
        wide
            ? PlayerOrientation.lockedLandscape
            : PlayerOrientation.lockedPortrait,
      ),
    );
    // 进入全屏后画中画/后台/暂停模式改为继承常规偏好，即时同步给 PiP。
    _sync();
  }

  /// 竖屏样式下的横屏视频点选集旁全屏按钮：切到标准横屏全屏。
  /// 与常规点播「横屏视频也使用竖屏样式」点全屏完全一致，但仍留在推荐全屏态
  /// （退出/返回依旧回刷剧流）。
  void _switchFeedStyleToLandscape() {
    if (!_feedFullscreen || _feedFullscreenWide) return;
    setState(() => _feedFullscreenWide = true);
    unawaited(
      AppDevice.setPlayerOrientation(PlayerOrientation.lockedLandscape),
    );
  }

  /// 标准全屏播放器退出：回到推荐刷剧流。
  void _exitFeedFullscreen() {
    if (!_feedFullscreen) return;
    setState(() => _feedFullscreen = false);
    recommendFullscreen.value = false;
    // 回到刷剧流：预开策略恢复「优先下一剧、本剧过半才预开」。
    _session.setFeedMode(true);
    unawaited(AppDevice.setPlayerOrientation(PlayerOrientation.portrait));
    // 回到刷剧流恢复「不自动画中画」，即时同步给 PiP。
    _sync();
  }

  Widget _page(BuildContext context) {
    // 推荐流的全屏态：脱离刷剧 UI，完全等同常规播放器。
    // 按钮 / 手势 / 画中画等一律继承常规逻辑，唯一特殊点是「退出/返回」回刷剧流。
    if (widget.feedMode && _feedFullscreen) {
      final mini = _pip.available && (!Platform.isIOS || !_audio)
          ? () => unawaited(_enterMini())
          : null;
      // 不传 onFullscreen：横屏播放器的全屏按钮走常规 _rotate 逻辑，
      // 横屏全屏 → 点退出全屏 → 竖屏详情（视频在上+简介选集）→ 再点全屏 → 回横屏全屏。
      // 这也正是常规播放器的「横屏全屏 ↔ 竖屏详情」互切行为。
      if (_feedFullscreenWide) {
        return LandscapePlayerPage(
          store: widget.store,
          handle: widget.handle,
          followSensor: false,
          // 退出箭头/系统返回键经 onExit 回到推荐刷剧流；全屏按钮由播放器内部处理。
          onExit: _exitFeedFullscreen,
          onMiniWindow: mini,
        );
      }
      // 竖屏样式（含「横屏视频也使用竖屏样式」开启时的横屏资源）：
      // 常规竖屏播放器（带标题 / 选集 / 详情 / 设置）。
      // 横屏资源在竖屏样式下，选集旁提供全屏按钮切到横屏全屏（与常规一致）；
      // 真·竖屏资源常规没有全屏按钮，不传 onFullscreen 保持一致。
      // 返回箭头/系统返回键经 onExit 回刷剧流。
      return PortraitPlayerPage(
        store: widget.store,
        handle: widget.handle,
        onFullscreen: _wideVideo ? _switchFeedStyleToLandscape : null,
        onExit: _exitFeedFullscreen,
        onMiniWindow: mini,
      );
    }
    final form = AppScope.formFactorOf(context);
    final mini = _pip.available && (!Platform.isIOS || !_audio)
        ? () => unawaited(_enterMini())
        : null;
    if (_audio && form != FormFactor.television) {
      return AudioPlayerPage(
        store: widget.store,
        handle: widget.handle,
        onMiniWindow: mini,
      );
    }
    if (desktopPlatform) {
      final size = MediaQuery.sizeOf(context);
      return switch (form) {
        FormFactor.phone when _padFullscreen.value => _padPage(context, mini),
        FormFactor.phone
            when _wideVideo &&
                !widget.feedMode &&
                !widget.store.playbackPreferences.portraitStyleForWide =>
          LandscapePlayerPage(
            store: widget.store,
            handle: widget.handle,
            onFullscreen: () => _padFullscreen.value = true,
            onMiniWindow: mini,
          ),
        FormFactor.phone => PortraitPlayerPage(
          store: widget.store,
          handle: widget.handle,
          onShortcutFullscreen: () => _padFullscreen.value = true,
          onMiniWindow: mini,
          feedMode: widget.feedMode,
        ),
        FormFactor.pad => _padPage(context, mini),
        FormFactor.window
            when !_windowFullscreen &&
                (_padFullscreen.value || size.width <= size.height) =>
          _padPage(context, mini),
        FormFactor.window => PlayerPage(
          store: widget.store,
          handle: widget.handle,
          onWindowFullscreen: (value) => _windowFullscreen = value,
          onMiniWindow: mini,
        ),
        FormFactor.television => TelevisionPlayerPage(handle: widget.handle),
      };
    }
    final portraitStyle = widget.store.playbackPreferences.portraitStyleForWide;
    return switch (form) {
      // 推荐沉浸刷剧：真平板（含 iPad）与手机一致走竖屏沉浸播放器，不进
      // _padPage 退化成普通播放器。否则普通播放器的标题/追剧/锁/选集条会与
      // RecommendPage 的「推荐 上滑换剧」顶栏叠在同一行，右上按钮重叠，观感
      // 也变成「直接全屏、没有刷剧流」。点全屏仍由 _enterFeedFullscreen 接管。
      //
      // 严格限域、绝不影响 iPhone：判定用物理尺寸 shortestSide>=600（平板阈值，
      // 与 formFactorOf 的 auto 判定一致），而不是 formFactor 本身。formFactor
      // 可被用户在「显示模式」里手动设成 pad/window；若仅按 form 判定，iPhone
      // 手动选 pad 模式也会命中本分支而改变原有表现。加尺寸 guard 后：
      //  - 真 iPad（shortestSide>=600）→ 命中，走沉浸刷剧（本次修复目标）；
      //  - iPhone（shortestSide 恒 <600，横竖屏皆然）→ 一律不命中，无论其显示
      //    模式是 phone/pad/window，表现与改动前逐字节一致。
      // 仅作用于 feedMode（推荐刷剧），常规点播的大屏行为完全不变。
      FormFactor.pad || FormFactor.window
          when widget.feedMode && MediaQuery.sizeOf(context).shortestSide >= 600 =>
        PortraitPlayerPage(
          store: widget.store,
          handle: widget.handle,
          onFullscreen: () => _enterFeedFullscreen(),
          onShortcutFullscreen: () => _enterFeedFullscreen(),
          onMiniWindow: mini,
          feedMode: true,
        ),
      FormFactor.pad || FormFactor.window => _padPage(context, mini),
      FormFactor.phone
          when _wideVideo &&
              !widget.feedMode &&
              !(portraitStyle &&
                  MediaQuery.orientationOf(context) == Orientation.portrait) =>
        LandscapePlayerPage(
          store: widget.store,
          handle: widget.handle,
          followSensor: !portraitStyle,
          onMiniWindow: mini,
        ),
      FormFactor.phone => PortraitPlayerPage(
        store: widget.store,
        handle: widget.handle,
        // 推荐刷剧流：点全屏脱离刷剧 UI，进入与资源方向一致的常规播放器
        // （竖屏剧→竖屏播放器，横屏剧→横屏播放器），由 _enterFeedFullscreen 分流。
        onFullscreen: widget.feedMode
            ? () => _enterFeedFullscreen()
            : _wideVideo
            ? () => unawaited(
                AppDevice.setPlayerOrientation(PlayerOrientation.landscape),
              )
            : null,
        onShortcutFullscreen: widget.feedMode
            ? () => _enterFeedFullscreen()
            : null,
        onMiniWindow: mini,
        feedMode: widget.feedMode,
      ),
      FormFactor.television => TelevisionPlayerPage(handle: widget.handle),
    };
  }

  Widget _padPage(BuildContext context, VoidCallback? mini) {
    final size = MediaQuery.sizeOf(context);
    if (_padFullscreen.value || size.width > size.height) {
      // 真 iPad 横屏播放对齐 iPhone：用带「返回 + 标题 + 追剧书签」顶栏的
      // LandscapePlayerPage，全屏/返回/选集交互与 iPhone 完全一致。
      //
      // 不再锁横屏：上一版 lockLandscape 把系统方向锁死为横屏，导致
      // LandscapePlayerPage 内的 _rotate() 请求竖屏被系统忽略 →「返回失效、
      // 退出全屏无反应、翻转到竖屏后卡在横屏全屏态进不去也出不来」。改为
      // 跟随传感器（与 iPhone 横屏播放器一致），翻转时正常切竖屏详情页，
      // 竖屏选集在下方、横屏选集在右侧，全部恢复标准交互。
      //
      // 严格限域：FormFactor.pad/window + 物理短边 >= 600 才是平板，
      // iPhone 即便手动切到 pad 模式短边也 < 600，不命中本分支；桌面窗口
      // 走原 PlayerPage 不变。竖屏、iPhone、电视均不受影响。
      final form = AppScope.formFactorOf(context);
      final isPad =
          Platform.isIOS &&
          (form == FormFactor.pad || form == FormFactor.window) &&
          size.shortestSide >= 600;
      if (isPad) {
        return LandscapePlayerPage(
          store: widget.store,
          handle: widget.handle,
          onMiniWindow: mini,
          // 仅 iPad 且开启「横屏视频也使用竖屏样式」时：从图一（竖屏样式）
          // 点全屏进到竖屏详情页后，再点全屏应回到图一，而不是把横屏控件
          // 塞进竖屏。设回 false 即切回竖屏样式播放器，方向同步恢复 auto。
          // 未开启该偏好时注入 null，走原来的竖屏铺满/横屏逻辑，行为照旧。
          onBackToPortraitStyle:
              widget.store.playbackPreferences.portraitStyleForWide
                  ? () => _padFullscreen.value = false
                  : null,
        );
      }
      return PlayerPage(
        store: widget.store,
        handle: widget.handle,
        padFullscreen: _padFullscreen,
        onMiniWindow: mini,
      );
    }
    final portraitStyle = widget.store.playbackPreferences.portraitStyleForWide;
    return _wideVideo && !portraitStyle
        ? LandscapePlayerPage(
            store: widget.store,
            handle: widget.handle,
            onFullscreen: () => _padFullscreen.value = true,
            onMiniWindow: mini,
          )
        : PortraitPlayerPage(
            store: widget.store,
            handle: widget.handle,
            onFullscreen: _wideVideo ? () => _padFullscreen.value = true : null,
            onShortcutFullscreen: desktopPlatform
                ? () => _padFullscreen.value = true
                : null,
            onMiniWindow: mini,
          );
  }
}
