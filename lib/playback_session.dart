import 'dart:async';
import 'dart:io';
import 'dart:ui' show PlatformDispatcher, Size;

import 'package:flutter/foundation.dart';
import 'package:media_kit/media_kit.dart';

import 'android_exo_player.dart';
import 'app_language.dart';
import 'core_bridge.dart';
import 'danmaku_controller.dart';
import 'danmaku_style.dart';
import 'diary_service.dart';
import 'external_player.dart';
import 'follow_state.dart';
import 'local_store.dart';
import 'media_controls.dart';
import 'models.dart';
import 'playback_loader.dart';
import 'playback_preferences.dart';
import 'playback_preloader.dart';
import 'playback_recovery.dart';

final _mpvHardwareLog = RegExp(
  r'hwdec|videotoolbox|hardware decod|software decoding|CVOpenGLESTexture',
  caseSensitive: false,
);

Size? videoDisplaySize(VideoParams parameters) {
  final width = (parameters.dw ?? 0) > 0 ? parameters.dw! : parameters.w ?? 0;
  final height = (parameters.dh ?? 0) > 0 ? parameters.dh! : parameters.h ?? 0;
  if (width <= 0 || height <= 0) return null;
  final rotation = (parameters.rotate ?? 0) % 180;
  return rotation == 90
      ? Size(height.toDouble(), width.toDouble())
      : Size(width.toDouble(), height.toDouble());
}

bool audioOnly(Tracks tracks) {
  bool real(String id) => id != 'auto' && id != 'no';
  return tracks.audio.any((track) => real(track.id)) &&
      !tracks.video.any(
        (track) =>
            real(track.id) && track.albumart != true && track.image != true,
      );
}

final _diagnosticAddress = RegExp(r'[a-z]+://\S+', caseSensitive: false);

String _diagnostic(Object error) {
  final text = error.toString().replaceAll(_diagnosticAddress, '[地址]');
  return text.length > 300 ? text.substring(0, 300) : text;
}

String _diagnosticPlaybackTarget(String? address) {
  if (address == null || address.isEmpty) return 'unknown';
  final uri = Uri.tryParse(address);
  if (uri == null) return 'unknown';
  if (uri.scheme == 'file') return 'local_file';
  if (!const {'http', 'https', 'tcp', 'tls'}.contains(uri.scheme)) {
    return 'unknown';
  }
  final host = uri.host;
  if (host.isEmpty) return 'unknown';
  if (host.toLowerCase() == 'localhost' ||
      InternetAddress.tryParse(host)?.isLoopback == true) {
    return 'loopback port=${uri.port}';
  }
  return 'remote';
}

class PlaybackSession extends ChangeNotifier {
  PlaybackSession({
    required this.repository,
    required this.store,
    required this.detail,
    required this._player,
    this._standby,
    this._nativeFallback,
    required int index,
    double position = 0,
    bool autoplay = true,
    this.recordHistory = true,
    this.feedMode = false,
    this.seedPlan,
  }) : _engaged = autoplay,
       _index = index,
       _epoch = store.profileEpoch {
    final preferences = store.playbackPreferences;
    _speed = preferences.speed;
    _quality = preferences.quality;
    _danmakuEnabled = preferences.danmaku;
    _videoFit = preferences.videoFit;
    _unmutedVolume = store.playerVolume.clamp(1.0, 100.0);
    unawaited(_player.setVolume(_unmutedVolume));
    _loader = PlaybackLoader(repository);
    _preloader = PlaybackPreloader(repository)..addListener(_prime);
    // 推荐沉浸刷剧：把上一部剧预热好的首集计划种进 preloader，
    // play(index) 会直接命中 warmed 路径，滑到这一部时无需再 resolve。
    final seed = seedPlan;
    if (seed != null && seed.url.isNotEmpty) {
      _preloader.seed(
        detail.drama,
        detail.episodes[index],
        seed,
        quality: _quality,
        online: false,
      );
    }
    danmaku = DanmakuController(repository)
      ..setEnabled(_danmakuEnabled)
      ..setMergeWindow(preferences.danmakuMerge)
      ..setBlockedWords(preferences.danmakuWords);
    store.addListener(_accessChanged);
    store.addListener(_syncDanmakuOptions);
    store.addListener(_syncMedia);
    _lastAutoPip = store.playbackPreferences.autoPictureInPicture;
    _lastBackground = store.playbackPreferences.backgroundPlayback;
    store.addListener(_syncLeaveBehavior);
    if (Platform.isIOS && !kReleaseMode) {
      for (final target in [_player, ?_standby]) {
        _mpvLogSubscriptions.add(
          target.stream.log.listen((log) => _logMpvHardware(target, log)),
        );
      }
    }
    _bind();
    _saveTimer = Timer.periodic(
      const Duration(seconds: 5),
      (_) => saveProgress(quiet: true),
    );
    _healthTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (_closed || !_acceptErrors || _loading || _error != null) return;
      if (_health.stalled(
        position: player.state.position,
        playing: player.state.playing && _playIntent,
        foreground: _foreground,
        now: DateTime.now(),
      )) {
        DiaryService.add(
          '[Play] 停滞检测 位置=${player.state.position.inSeconds}s '
          '播放=${player.state.playing} 缓冲=${player.state.buffering}',
        );
        unawaited(_recover('position_stalled_20s'));
      }
    });
    unawaited(play(index, position: position, playWhenReady: autoplay));
  }

  void _bind() {
    for (final subscription in _subscriptions) {
      unawaited(subscription.cancel());
    }
    _subscriptions.clear();
    final size = videoDisplaySize(player.state.videoParams);
    if (size != null) _videoSize = size;
    if (audioOnly(player.state.tracks)) _audioDetected = true;
    _buffering(player.state.buffering);
    final stream = player.stream;
    final queue = _queuePlayer;
    _subscriptions.addAll([
      if (queue != null) queue.onQueueTransition.listen(_handleQueueTransition),
      stream.error.listen(_playerError),
      stream.completed.listen(_completed),
      stream.position.listen((position) {
        if (!_closed && _openedIndex == _index && position > Duration.zero) {
          _resumePosition = position.inMilliseconds / 1000;
          if (position >= const Duration(seconds: 2)) {
            unawaited(_logVideoOutput(player.state.videoParams));
          }
        }
        _sync();
      }),
      stream.playing.listen((playing) {
        if (!playing) {
          endBoost();
          _networkSpeed = 0;
        }
        _sync();
      }),
      stream.buffering.listen((buffering) {
        _buffering(buffering);
        _sync();
      }),
      for (final changes in [stream.duration, stream.buffer, stream.rate])
        changes.listen((_) => _sync()),
      stream.tracks.listen((tracks) {
        if (_audioDetected || !audioOnly(tracks)) return;
        _audioDetected = true;
        _notify();
      }),
      stream.videoParams.listen((parameters) {
        final size = videoDisplaySize(parameters);
        if (size == null || _closed) return;
        _videoSize = size;
        _notify();
        unawaited(_logVideoOutput(parameters));
      }),
    ]);
  }

  int? _networkSpeed;
  bool _speedReading = false;
  Duration? _speedResumeAt;
  DateTime? _speedResumeDeadline;

  void _holdNetworkSpeed() {
    _speedResumeAt = player.state.position;
    _speedResumeDeadline = DateTime.now().add(const Duration(seconds: 15));
  }

  final _mpvLogSubscriptions = <StreamSubscription<PlayerLog>>[];
  String _videoOutputSession = '';

  void _logMpvHardware(Player target, PlayerLog log) {
    final message = log.text.trim();
    if (_closed ||
        (!_mpvHardwareLog.hasMatch(log.prefix) &&
            !_mpvHardwareLog.hasMatch(message))) {
      return;
    }
    final role = identical(target, _player) ? 'active' : 'standby';
    unawaited(
      repository.recordVideoDiagnostic(
        'mpv player=$role [${log.prefix}/${log.level}] $message',
      ),
    );
  }

  Future<void> _logVideoOutput(VideoParams parameters) async {
    final platform = player.platform;
    if (!player.state.playing ||
        player.state.buffering ||
        player.state.position < const Duration(seconds: 2)) {
      return;
    }
    final session = _plan?.session ?? '';
    if (session.isEmpty || session == _videoOutputSession) return;
    if (platform is SeamlessQueuePlayer) {
      final queue = platform as SeamlessQueuePlayer;
      _videoOutputSession = session;
      final info = await queue.videoDiagnostics().catchError(
        (Object _) => null,
      );
      if (_closed || _plan?.session != session || player.platform != platform) {
        return;
      }
      if (info != null) {
        final plan = _plan;
        await repository.recordVideoDiagnostic(
          'backend=${info['backend']} software=${info['software']} '
          'low_memory=${info['lowMemory']} session=$session '
          'decrypt=${plan?.decryptedUrl.isNotEmpty ?? false} '
          'local=${plan?.local ?? false} '
          'video=${info['videoCodec']} audio=${info['audioCodec']} '
          'fps=${info['fps']} size=${info['width']}x${info['height']} '
          'dropped=${info['droppedFrames']}',
        );
      }
      return;
    }
    if (platform is! NativePlayer) return;
    _videoOutputSession = session;
    final decoder = store.playbackPreferences.televisionDecoder.name;
    final values = <String, String>{};
    for (final name in [
      'hwdec',
      'hwdec-current',
      'current-vo',
      'video-codec',
      'container-fps',
    ]) {
      try {
        final value = await platform.getProperty(name);
        values[name] = value.isEmpty ? 'unavailable' : value;
      } catch (error) {
        values[name] = tr('读取失败({0})', [error.runtimeType]);
      }
      if (_closed || _plan?.session != session || player.platform != platform) {
        return;
      }
    }
    await repository.recordVideoDiagnostic(
      'decoder=$decoder session=$session hwdec=${values['hwdec-current']} '
      'hwdec_option=${values['hwdec']} '
      'vo=${values['current-vo']} codec=${values['video-codec']} '
      'fps=${values['container-fps']} format=${parameters.pixelformat} '
      'hw_format=${parameters.hwPixelformat} size=${parameters.w}x${parameters.h}',
    );
  }

  final AppRepository repository;
  final LocalStore store;

  /// 是否把观看进度写入历史。推荐刷剧流初始为 false：刷过的剧不进历史；
  /// 点进全屏后由 beginHistoryRecording 打开，此后进度写入历史。
  bool recordHistory;

  /// 推荐沉浸刷剧模式：预开/长视频缓冲策略改为「优先预开下一剧，
  /// 本剧下一集只在进度过半后追加」，常规点播保持原样。
  /// 注意这只是「预开策略」开关：进入全屏时由 setFeedMode(false) 临时切回
  /// 常规点播策略（本剧下一集尽早预开、长视频缓冲给本剧），退出全屏恢复；
  /// 手势 / UI 的 feedMode 是 PlaybackPage / PortraitPlayerPage 上的独立字段。
  bool feedMode;

  /// 推荐沉浸刷剧：本集播放「真正跑完」时由 PlaybackPage 注入的回调。
  /// 刷剧态（feedMode=true）且非早退时，优先交给它进全屏（竖屏样式），
  /// 随后 session 在同一处继续切下一集（见 _completed），避免「播完切集」
  /// 与「播完进全屏」分成两个监听产生竞态。进全屏后 setFeedMode(false)
  /// 令本回调不再触发，恢复常规点播连播；退出全屏回到刷剧态后重新生效。
  void Function()? onFeedEpisodeComplete;

  /// 推荐沉浸刷剧：本剧「只有一集」且该集播放「真正跑完」时由 PlaybackPage 注入的回调。
  /// 单集剧不发 onFeedEpisodeComplete（不进全屏），改由此回调通知 RecommendPage
  /// 上滑换下一部剧（见 app_scope.recommendAdvanceDrama）。多集剧仍走进全屏链路。
  /// 仅刷剧态（feedMode=true）生效，常规点播不触发。
  void Function()? onFeedSingleEpisodeComplete;

  /// 推荐沉浸刷剧进出全屏时切换预开策略：
  /// - 刷剧态 feedMode=true：本剧下一集过半才预开，资源优先给下一剧预热；
  /// - 全屏态 feedMode=false：等同常规点播，本剧下一集尽早预开、长视频缓冲给本剧。
  ///
  /// 只改动本 session 的预开门槛，不触碰推荐流的「下一剧」预热缓存
  /// （那部分由 RecommendPage 独立持有），因此退出全屏后仍能丝滑刷剧。
  void setFeedMode(bool value) {
    if (_closed || feedMode == value) return;
    feedMode = value;
    _syncPreload();
  }

  /// 由推荐流预热好的首集播放计划，构造时种入 preloader 供首播直接命中。
  final PlaybackPlan? seedPlan;
  DramaDetail detail;
  Player _player;
  Player? _standby;
  final Player Function()? _nativeFallback;
  bool _engineFellBack = false;
  late final DanmakuController danmaku;
  late final PlaybackLoader _loader;
  late final PlaybackPreloader _preloader;
  final _recovery = PlaybackRecovery();
  final _health = PlaybackHealth();
  final int _epoch;
  final List<StreamSubscription<dynamic>> _subscriptions = [];
  Timer? _saveTimer;
  Timer? _healthTimer;
  Timer? _errorTimer;
  Timer? _boostTimer;
  Timer? _stallTimer;
  Timer? _volumeTimer;
  Timer? _sleepTimer;
  Timer? _standbyIdleTimer;
  Timer? _resumeTimer;
  Timer? _seekWatchdog;
  Timer? _firstFrameWatchdog;
  DateTime? _pausedSince;
  DateTime? _leftForegroundAt;
  bool _playIntentBeforeBackground = false;

  /// 后台停留超过该时长再回到前台，未完成的加载直接重开：
  /// iOS 挂起期间在途请求多半已经断开，继续等只会走到超时。
  static Duration backgroundReloadAfter = const Duration(seconds: 10);
  DateTime? _sleepAt;
  int _sleepMinutes = 0;
  bool _sleepAtEpisodeEnd = false;
  bool _advancingSeason = false;
  Future<void> _operations = Future<void>.value();
  Future<void> _rates = Future<void>.value();
  int _index;
  int _openedIndex = -1;
  int _generation = 0;
  int _seekSequence = 0;
  bool _loading = true;
  bool _online = false;
  bool _localFailure = false;
  bool _loginRequired = false;
  bool _loggedBuffering = false;
  bool _closed = false;
  bool _acceptErrors = false;
  bool _foreground = true;
  bool _visible = true;
  bool _playIntent = true;
  bool _pendingError = false;
  bool _boosting = false;
  bool _boostLocked = false;
  bool _locked = false;
  bool _engaged;
  bool _staleAudio = false;
  bool _audioDetected = false;
  bool _stalled = false;
  String _loadingMessage = tr('正在准备播放');
  String? _error;
  String? _saveWarning;
  String? _savedProgressKey;
  bool _savedQuietly = false;
  PlaybackPlan? _plan;
  PlaybackPlan? _standbyPlan;
  int _standbyIndex = -1;
  bool _standbyOpen = false;
  DateTime _standbyAt = DateTime(2000);
  PlaybackPlan? _queuedPlan;
  int _queuedIndex = -1;
  String _queuedTag = '';
  DateTime _queuedAt = DateTime(2000);
  int _queueSequence = 0;

  SeamlessQueuePlayer? get _queuePlayer => switch (_player.platform) {
    final SeamlessQueuePlayer queue => queue,
    _ => null,
  };

  bool get _canFallbackEngine =>
      !_engineFellBack && _nativeFallback != null && _queuePlayer != null;

  String _mediaUrl(Player target, PlaybackPlan plan) =>
      target.platform is SeamlessQueuePlayer
      ? plan.decryptedOrRawUrl
      : plan.url;
  double _openedAt = 0;
  double _speed = 1;
  int _quality = 0;
  bool _danmakuEnabled = true;
  // 推荐沉浸刷剧：本 session 内用户是否手动切过弹幕。
  // 未手动切过时，每次 setPlan 按本集有无弹幕数据决定默认开关；
  // 用户一旦手动切换则尊重其选择，后续切集不再自动改写。
  // 每个刷剧 handle 一部剧一个 session，切剧会新建 session 重新计算默认值。
  bool _feedDanmakuTouched = false;
  Size? _videoSize;
  VideoFit _videoFit = VideoFit.auto;
  double _resumePosition = 0;
  double _unmutedVolume = 100;

  Player get player => _player;

  Player? get standby => _standbyOpen ? _standby : null;
  int get standbyIndex => _standbyOpen ? _standbyIndex : -1;
  int get index => _index;
  Episode get episode => detail.episodes[_index];
  bool get loading => _loading;
  String get loadingMessage => _loadingMessage;
  String? get error => _error;
  bool get localFailure => _localFailure;
  bool get loginRequired => _loginRequired;
  String? get saveWarning => _saveWarning;
  bool get ready => !_loading && _error == null;

  bool get stalled => _stalled;

  bool get paused => !_playIntent;
  bool get boosting => _boosting;
  bool get boostLocked => _boostLocked;
  bool get locked => _locked;
  Size? get videoSize => _videoSize;
  double get aspectRatio => switch (_videoSize) {
    final size? => size.width / size.height,
    null => 9 / 16,
  };
  bool get aspectKnown => _videoSize != null;
  bool get audio => episode.audio || _audioDetected;
  VideoFit get videoFit => _videoFit;
  double get speed => _speed;
  DateTime? get sleepAt => _sleepAt;
  int get sleepMinutes => _sleepMinutes;
  bool get sleepAtEpisodeEnd => _sleepAtEpisodeEnd;
  int get quality => _quality;
  bool get local => _plan?.local == true;
  List<int> get qualities => _plan?.qualities ?? const [];
  bool get danmakuSupported => SourceSite.byId(detail.drama.source).danmaku;
  bool get danmakuEnabled => _danmakuEnabled;
  bool get backgroundPlayback => _backgroundPlayback;

  PlaybackPreferences get preferences => _preferences;
  DanmakuStyle get danmakuStyle => DanmakuStyle.of(store.playbackPreferences);
  bool get hasPrevious => _index > 0;
  bool get hasNext => _index + 1 < detail.episodes.length;

  /// 是否还能「往后」：本季还有下一集，或本季播完但有下一季。
  /// 供常规播放器/画中画/系统媒体控制的「下一集」按钮启用判断使用。
  bool get hasNextOrSeason => hasNext || detail.nextSeason != null;
  String get qualityLabel {
    final plan = _plan;
    if (plan != null && plan.local) {
      return plan.quality > 0 ? tr('本地 {0}P', [plan.quality]) : tr('本地');
    }
    if (_quality > 0) return '${_quality}P';
    return plan != null && plan.quality > 0
        ? tr('自动（{0}P）', [plan.quality])
        : tr('自动');
  }

  double get currentPosition =>
      _openedIndex == _index && player.state.position > Duration.zero
      ? player.state.position.inMilliseconds / 1000
      : _resumePosition;

  bool get _usable => !_closed && store.profileEpoch == _epoch;
  bool _current(int ticket) => _usable && ticket == _generation;

  PlaybackPreferences get _preferences => store.playbackPreferences.copyWith(
    speed: _speed,
    quality: _quality,
    danmaku: _danmakuEnabled,
    videoFit: _videoFit,
    autoAdvance: true,
    preload: true,
  );

  double get _rate => _boosting ? store.playbackPreferences.boostSpeed : _speed;

  void _buffering(bool buffering) {
    if (buffering != _loggedBuffering) {
      _loggedBuffering = buffering;
    }
    _stallTimer?.cancel();
    if (buffering) {
      _stallTimer = Timer(const Duration(milliseconds: 500), () {
        if (_closed || !player.state.buffering) return;
        _stalled = true;
        _notify();
      });
    } else if (_stalled) {
      _stalled = false;
      _notify();
    }
  }

  void _notify() {
    if (_closed) return;
    notifyListeners();
    _syncMedia();
  }

  void _accessChanged() {
    if (_closed) return;
    if (store.profileEpoch != _epoch || store.locked) {
      _preloader.clear();
      _dropStandby();
      _dropQueuedNext();
      _playIntent = false;
      endBoost();
      unawaited(player.pause());
      _notify();
    }
    if (store.profileEpoch != _epoch ||
        store.locked ||
        !store.allowsSource(detail.drama.source)) {
      danmaku.setPlan(null);
    }
  }

  void _syncDanmakuOptions() {
    if (_closed) return;
    final preferences = store.playbackPreferences;
    danmaku.setMergeWindow(preferences.danmakuMerge);
    danmaku.setBlockedWords(preferences.danmakuWords);
  }

  void _sync() {
    _syncDanmaku();
    _syncPreload();
    _syncMedia();
  }

  bool get _backgroundPlayback => store.playbackPreferences.backgroundPlayback;

  bool get _videoHidden => Platform.isIOS && !_visible && _backgroundPlayback;

  // 「离开应用后」三选一（离开即暂停 / 后台播放 / 自动画中画）在设置页修改时，
  // 必须让播放页重新 _sync()，否则画中画的 autoEnter 停留在旧值：例如之前选过
  // 「自动画中画」，改成「后台播放」后不重新同步，划掉应用仍被系统自动拉起画中画。
  bool _lastAutoPip = false;
  bool _lastBackground = false;

  void _syncLeaveBehavior() {
    if (_closed) return;
    final pip = store.playbackPreferences.autoPictureInPicture;
    final background = store.playbackPreferences.backgroundPlayback;
    if (pip == _lastAutoPip && background == _lastBackground) {
      // 首次注册时记录初值，仍需让播放页据当前值同步一次。
      return;
    }
    _lastAutoPip = pip;
    _lastBackground = background;
    _notify();
  }

  void _syncMedia() {
    if (_closed) return;
    final controls = MediaControls.instance;
    if (!_engaged || !_usable || store.locked) {
      controls.release(this);
      return;
    }
    if (!_playIntent && !controls.owns(this)) return;
    final state = player.state;
    final playing = _playIntent && state.playing;
    if (!_backgroundPlayback) {
      controls.track(this, playing, _mediaCommand);
      return;
    }
    final opened = ready && _openedIndex == _index;
    controls.update(
      this,
      MediaState(
        title: detail.drama.title,
        subtitle: episode.title,
        artwork: repository.knownCover(detail.drama) ?? '',
        active: _playIntent && _error == null,
        playing: playing,
        position: opened ? state.position : Duration.zero,
        duration: opened ? state.duration : Duration.zero,
        rate: state.rate,
        hasPrevious: hasPrevious,
        hasNext: hasNextOrSeason,
      ),
      _mediaCommand,
    );
  }

  void _mediaCommand(MediaCommand command, Duration? position) {
    if (_closed) return;
    switch (command) {
      case MediaCommand.play:
        if (paused) togglePlayback();
      case MediaCommand.pause:
        _pause();
      case MediaCommand.toggle:
        if (paused) {
          togglePlayback();
        } else {
          _pause();
        }
      case MediaCommand.next:
        unawaited(next());
      case MediaCommand.previous:
        unawaited(previous());
      case MediaCommand.seek:
        if (position != null) unawaited(seekTo(position));
    }
  }

  void pause() => _pause();

  /// 换源前让本会话「让位」：彻底停住播放且不安排自动恢复/预热，
  /// 避免新片播放页 push 上来后，栈里的旧会话仍在后台出声（双播放）。
  /// 不 dispose——页面返回时仍会走自身 dispose 正常释放。
  void stopForSourceSwitch() {
    if (_closed) return;
    _playIntent = false;
    endBoost();
    _cancelResumeWatchdog();
    _cancelStandbyIdle();
    _preloader.clear();
    _dropStandby();
    _dropQueuedNext();
    unawaited(player.pause());
    unawaited(saveProgress());
    _notify();
  }

  void _pause() {
    if (!_usable || !_playIntent) return;
    if (ready && player.state.playing) {
      togglePlayback();
      return;
    }
    _stop();
    _cancelResumeWatchdog();
    _cancelFirstFrameWatchdog();
    _pausedSince = DateTime.now();
    _scheduleStandbyIdle();
    _notify();
  }

  void _syncDanmaku() {
    if (_closed) return;
    final state = player.state;
    danmaku.update(
      position: state.position,
      duration: state.duration,
      speed: state.rate,
      playing: state.playing && _playIntent && !state.completed,
      buffering: state.buffering,
      foreground: _foreground,
      available:
          ready &&
          _openedIndex == _index &&
          _usable &&
          !store.locked &&
          store.allowsSource(detail.drama.source),
    );
  }

  /// 短剧单集只有几分钟：若等进度过半或只剩 45 秒才准备下一集，
  /// 慢源（解析可达数十秒）的预加载来不及完成，切集时再取消重来，
  /// 连播几集就会一直转圈。短剧从开播几秒后就提前准备下一集。
  static const _shortEpisode = Duration(minutes: 8);

  void _syncPreload() {
    if (_closed) return;
    // 正在解析并等待切集复用的预加载（见 play 里的 join）不能被这里清掉。
    if (_loading) return;
    if (!_foreground ||
        _plan?.local == true ||
        !ready ||
        _openedIndex != _index ||
        !_usable ||
        !_engaged ||
        store.locked ||
        !hasNext) {
      _preloader.clear();
      return;
    }
    final state = player.state;
    final duration = state.duration.inMilliseconds;
    final position = state.position.inMilliseconds;
    final ahead = state.buffer.inMilliseconds - position;
    final shortEpisode =
        duration > 0 && duration <= _shortEpisode.inMilliseconds;
    if (feedMode) {
      // 推荐沉浸刷剧：过半前把缓冲资源让给「预开下一剧」（推荐流预热器负责），
      // 本剧下一集的预开/预加载推迟到进度过半之后再追加。
      if (duration <= 0 || position < duration ~/ 2) {
        _preloader.pause();
        return;
      }
    }
    if (_standby != null) {
      if (_standbyOpen &&
          DateTime.now().difference(_standbyAt) > const Duration(minutes: 8)) {
        _dropStandby();
      }
      if (_standbyIndex >= 0 ||
          duration <= 0 ||
          (!shortEpisode && duration - position > 45000) ||
          ahead < 3000) {
        return;
      }
    } else if (_queuePlayer != null) {
      if (_sleepAtEpisodeEnd) {
        _dropQueuedNext();
        return;
      }
      if (_queuedIndex >= 0 &&
          DateTime.now().difference(_queuedAt) > const Duration(minutes: 8)) {
        _dropQueuedNext();
      }
      if (_queuedIndex >= 0 ||
          duration <= 0 ||
          (!shortEpisode && duration - position > 45000) ||
          ahead < 3000) {
        return;
      }
    } else {
      if (!state.playing || state.buffering || !_playIntent) {
        // 缓冲抖动或暂停时不取消已经在路上的预加载（慢源解析几十秒）。
        _preloader.hold();
        return;
      }
      if (duration <= 0 ||
          position < 2000 ||
          (!shortEpisode &&
              position < duration ~/ 2 &&
              duration - position > 45000) ||
          ahead < 5000) {
        return;
      }
    }
    _preloader.prepare(
      detail.drama,
      detail.episodes[_index + 1],
      quality: _quality,
      online: _online,
    );
  }

  void _playerError(String error) {
    if (_closed || !_acceptErrors || error.trim().isEmpty) return;
    final target = _diagnosticAddress.firstMatch(error)?.group(0);
    final plan = _plan;
    final planned = plan?.local == true
        ? 'local_file'
        : _diagnosticPlaybackTarget(plan?.url);
    DiaryService.add(
      '[Play] 播放器报错：${_diagnostic(error)} '
      'error_target=${_diagnosticPlaybackTarget(target)} plan_target=$planned',
    );
    if (_canFallbackEngine) {
      unawaited(_fallbackEngine('player_error'));
      return;
    }
    _queueRecovery('player_error');
  }

  void _completed(bool completed) {
    if (!completed || _loading || _closed || !_acceptErrors || _error != null) {
      return;
    }
    final duration = player.state.duration;
    final position = player.state.position;
    if (duration <= Duration.zero
        ? position <= Duration.zero
        : position < duration - const Duration(seconds: 2)) {
      _queueRecovery('early_completion');
      return;
    }
    // 推荐沉浸刷剧：刷剧态本集进度跑完，按「本剧集数 / 当前集位置 / 有无下一季」收尾：
    // 1) 本剧只有一集：不进全屏，通知 RecommendPage 上滑换下一部剧；
    // 2) 本剧还有下一集：先交给 page 进全屏（竖屏样式），随后切下一集；
    // 3) 本剧最后一集（多集）+ 有下一季：进全屏后切下一季第一集；
    // 4) 本剧最后一集（多集）+ 无下一季：进全屏后回到本剧第一集，循环播放。
    // 「进全屏 + 切集」在同一处决策，消除双监听竞态；进全屏时 setFeedMode(false)
    // 已把预开策略切回常规点播，切集后全屏内直接接着播，不会停在已播完的本集。
    if (_foreground && feedMode) {
      if (detail.episodes.length == 1 && onFeedSingleEpisodeComplete != null) {
        // 只有一集：不进全屏。睡眠定时到点则停播，否则换下一部剧。
        // 与其他收尾分支一致：_sleepAtEpisodeEnd 时不推进，避免先换剧再清标志导致定时失效。
        if (_sleepAtEpisodeEnd) {
          _clearSleep();
          _stop();
          _notify();
        } else {
          onFeedSingleEpisodeComplete!();
        }
        return;
      }
      if (onFeedEpisodeComplete != null) {
        onFeedEpisodeComplete!();
        if (!_sleepAtEpisodeEnd) {
          if (hasNext) {
            // 还有下一集：进全屏播下一集。
            unawaited(play(_index + 1));
          } else if (detail.nextSeason != null) {
            // 本季最后一集且有下一季：进全屏切下一季第一集。
            unawaited(_playNextSeason());
          } else {
            // 本季最后一集且无下一季：进全屏回本剧第一集循环。
            unawaited(play(0));
          }
        }
        return;
      }
    }
    if (_foreground && hasNext && !_sleepAtEpisodeEnd) {
      unawaited(play(_index + 1));
    } else if (_foreground &&
        !_sleepAtEpisodeEnd &&
        detail.nextSeason != null) {
      unawaited(_playNextSeason());
    } else {
      if (_sleepAtEpisodeEnd) _clearSleep();
      _stop();
      _notify();
    }
  }

  void _stop() {
    _playIntent = false;
    endBoost();
    unawaited(player.pause());
    unawaited(saveProgress());
  }

  void syncSeasons(List<DramaSeason> seasons) {
    if (_closed ||
        seasons.isEmpty ||
        identical(seasons, detail.seasons) ||
        !seasons.any((season) => season.drama.id == detail.drama.id)) {
      return;
    }
    detail = DramaDetail(
      detail.drama,
      detail.episodes,
      warning: detail.warning,
      seasons: seasons,
    );
  }

  bool get switchingSeason => _advancingSeason;

  Future<void> _playNextSeason() async {
    final season = detail.nextSeason;
    if (season == null) return;
    DiaryService.add('[Play] 本季播完，切换到${season.label}');
    await _switchSeason(season, resume: false);
  }

  Future<bool> playSeason(DramaSeason season) async {
    if (season.drama.id == detail.drama.id) return true;
    DiaryService.add('[Play] 手动切换到${season.label}');
    return _switchSeason(season, resume: true);
  }

  Future<bool> _switchSeason(DramaSeason season, {required bool resume}) async {
    if (_advancingSeason || !_usable) return false;
    _advancingSeason = true;
    final ticket = _generation;
    _dropStandby();
    _preloader.clear();
    _notify();
    try {
      await saveProgress();
      final next = await repository.detail(season.drama);
      if (!_current(ticket) || !_foreground) return false;
      if (next.episodes.isEmpty) {
        throw AppFailure(tr('{0}暂时没有可播放的分集', [season.label]));
      }
      final watch = resume ? store.watched(season.drama.id) : null;
      final index = resumeEpisodeIndex(next.episodes, watch);
      final position =
          watch != null &&
              !watch.finished &&
              watch.episode == next.episodes[index].number
          ? watch.position
          : 0.0;
      detail = DramaDetail(
        repository.catalogUpdates.current(season.drama).merge(next.drama),
        next.episodes,
        warning: next.warning,
        seasons: detail.seasons,
      );
      _openedIndex = -1;
      _index = index;
      _online = false;
      _notify();
      await play(index, position: position);
      return true;
    } catch (error) {
      DiaryService.add('[Play] 切换${season.label}失败：${_diagnostic(error)}');
      if (_current(ticket)) _stop();
      _notify();
      return false;
    } finally {
      _advancingSeason = false;
    }
  }

  void _clearSleep() {
    _sleepTimer?.cancel();
    _sleepTimer = null;
    _sleepAt = null;
    _sleepMinutes = 0;
    _sleepAtEpisodeEnd = false;
  }

  void setSleepTimer({int minutes = 0, bool episodeEnd = false}) {
    if (_closed) return;
    _clearSleep();
    if (episodeEnd) {
      _sleepAtEpisodeEnd = true;
      _dropQueuedNext();
    } else if (minutes > 0) {
      final after = Duration(minutes: minutes);
      _sleepMinutes = minutes;
      _sleepAt = DateTime.now().add(after);
      _sleepTimer = Timer(after, () {
        _clearSleep();
        if (!_closed) _stop();
        _notify();
      });
    }
    _notify();
  }

  void _queueRecovery(String reason) {
    if (_closed || !_acceptErrors || _error != null) return;
    _pendingError = true;
    if (!_foreground || (_errorTimer?.isActive ?? false)) return;
    final ticket = _generation;
    final position = player.state.position;
    _errorTimer = Timer(const Duration(milliseconds: 900), () {
      if (!_current(ticket) || !_foreground || !_acceptErrors) return;
      _pendingError = false;
      final state = player.state;
      if (state.playing &&
          !state.buffering &&
          (state.width ?? 0) > 0 &&
          state.position > position + const Duration(milliseconds: 300)) {
        return;
      }
      unawaited(_recover(reason));
    });
  }

  Future<void> _recover(String reason) async {
    final current = _plan;
    if (_closed ||
        !_acceptErrors ||
        !_foreground ||
        current == null ||
        _error != null) {
      return;
    }
    _acceptErrors = false;
    danmaku.setPlan(null);
    _errorTimer?.cancel();
    _pendingError = false;
    if (_canFallbackEngine) {
      await _fallbackEngine(reason);
      return;
    }
    final position = currentPosition;
    final action = current.local
        ? PlaybackRecoveryAction.stop
        : _recovery.next(current);
    DiaryService.add(
      '[Play] 自动恢复 原因=$reason 处理=${action.name} 线路=${current.routeIndex + 1}/${current.routeCount}',
    );
    if (action != PlaybackRecoveryAction.stop) {
      await play(_index, position: position, recovery: action);
      return;
    }
    _resumePosition = position;
    final ticket = _generation;
    try {
      await _serialize(() async {
        if (!_current(ticket)) return;
        try {
          await saveProgress();
          _openedIndex = -1;
          await player.stop();
        } finally {
          await _release(current.session);
        }
      });
    } catch (_) {}
    if (!_current(ticket)) return;
    _loading = false;
    _localFailure = current.local;
    _loginRequired = false;
    final symptom = switch (reason) {
      'position_stalled_20s' => tr('画面长时间没有进度'),
      'early_completion' => tr('视频提前结束'),
      'open_exception' => tr('视频打开失败'),
      _ => tr('播放器报错'),
    };
    _error = current.local
        ? tr('{0}，本地视频没能播放。可重试或重新下载，也可以改为在线播放。', [symptom])
        : tr('{0}，自动恢复未成功。可重试、换一集或选择其他清晰度。', [symptom]);
    _notify();
  }

  Future<void> _release(String session) async {
    if (session.isEmpty) return;
    await repository.release(session).catchError((Object _) {});
  }

  Future<void> _serialize(Future<void> Function() operation) {
    final next = _operations.catchError((Object _) {}).then((_) => operation());
    _operations = next;
    return next;
  }

  Future<void> _configure(Player target, PlaybackPlan plan) async {
    final platform = target.platform;
    if (platform is! NativePlayer) return;
    final decoder = store.playbackPreferences.televisionDecoder;
    final hwdec = switch (decoder) {
      TelevisionDecoder.software => 'no',
      TelevisionDecoder.hardwareDirect when Platform.isAndroid => 'mediacodec',
      TelevisionDecoder.hardware when Platform.isAndroid => 'mediacodec-copy',
      TelevisionDecoder.hardware when Platform.isIOS || Platform.isMacOS =>
        'videotoolbox-copy',
      TelevisionDecoder.hardware when Platform.isLinux => 'auto-copy',
      TelevisionDecoder.optimized || TelevisionDecoder.hardwareDirect
          when Platform.isIOS =>
        'videotoolbox,videotoolbox-copy',
      _ when Platform.isIOS => 'videotoolbox-copy',
      _ when Platform.isWindows => 'd3d11va',
      _ when Platform.isAndroid => 'auto-safe',
      _ when Platform.isMacOS => 'auto-safe',
      _ when Platform.isLinux => 'auto-safe',
      _ => null,
    };
    if (hwdec != null) {
      await platform.setProperty('hwdec', hwdec);
      if (Platform.isIOS) {
        String configured;
        try {
          configured = await platform.getProperty('hwdec');
          if (configured.isEmpty) configured = 'unavailable';
        } catch (error) {
          configured = tr('读取失败({0})', [error.runtimeType]);
        }
        final role = identical(target, _player) ? 'active' : 'standby';
        unawaited(
          repository.recordVideoDiagnostic(
            'configure player=$role session=${plan.session} '
            'decoder=${decoder.name} hwdec_requested=$hwdec '
            'hwdec_option=$configured',
          ),
        );
      }
    }
    if (Platform.isAndroid) {
      await platform.setProperty('hwdec-codecs', 'all');
      await platform.setProperty('vd-lavc-skiploopfilter', 'nonkey');
      await platform.setProperty('vd-lavc-threads', '4');
      await platform.setProperty('vd-lavc-fast', 'yes');
      await platform.setProperty('video-sync', 'audio');
      await platform.setProperty('framedrop', 'vo');
    }
    await platform.setProperty(
      'demuxer-lavf-o',
      [
        'seg_max_retry=3',
        'strict=experimental',
        'allowed_extensions=ALL',
        plan.local
            ? 'protocol_whitelist=[file,crypto,data]'
            : 'protocol_whitelist=[http,https,tcp,tls,crypto,data,file]',
        if (plan.decryptionKey.isNotEmpty)
          'decryption_key=${plan.decryptionKey}',
      ].join(','),
    );
    await platform.setProperty('network-timeout', '20');
    if (Platform.isIOS) {
      await platform.setProperty('vid', _videoHidden ? 'no' : 'auto');
    }
  }

  Future<void> play(
    int index, {
    double position = 0,
    PlaybackRecoveryAction? recovery,
    bool playWhenReady = true,
  }) async {
    if (!_usable || index < 0 || index >= detail.episodes.length) return;
    endBoost();
    _staleAudio = false;
    _cancelResumeWatchdog();
    _cancelFirstFrameWatchdog();
    if (index != _index) _online = false;
    if (recovery == null &&
        position == 0 &&
        _standbyOpen &&
        _standbyIndex == index &&
        !_online) {
      return _swap(index, playWhenReady);
    }
    if (recovery == null &&
        position == 0 &&
        _queuedPlan != null &&
        _queuedIndex == index &&
        !_online) {
      final queue = _queuePlayer;
      if (queue != null) {
        final advanced = await queue
            .advanceNextItem(play: _foreground && playWhenReady)
            .catchError((Object _) => false);
        if (advanced) {
          _commitQueuedTransition(
            index: index,
            playWhenReady: playWhenReady,
            auto: false,
          );
          return;
        }
      }
    }
    _dropStandby();
    _dropQueuedNext();
    final warmed = recovery == null
        ? _preloader.take(
            detail.drama,
            detail.episodes[index],
            quality: _quality,
            online: _online,
          )
        : null;
    // 预加载还在路上时接上它：慢源解析要几十秒，切集时取消重来等于再等一遍。
    // 只有没有可复用的预加载结果/进行中任务时才清空预加载器。
    final pending = recovery == null && warmed == null
        ? _preloader.join(
            detail.drama,
            detail.episodes[index],
            quality: _quality,
            online: _online,
          )
        : null;
    if (pending == null) _preloader.clear();
    final ticket = ++_generation;
    _seekSequence++;
    _seekWatchdog?.cancel();
    danmaku.setPlan(null);
    _acceptErrors = false;
    _pendingError = false;
    _errorTimer?.cancel();
    _health.reset();
    if (recovery == null) {
      _recovery.reset();
      _playIntent = playWhenReady;
    }
    _resumePosition = position;
    _openedAt = position;
    _index = index;
    _loading = true;
    _error = null;
    _localFailure = false;
    _loginRequired = false;
    _loadingMessage = switch (recovery) {
      PlaybackRecoveryAction.alternative => tr('正在切换备用线路'),
      PlaybackRecoveryAction.refresh => tr('正在重新获取播放地址'),
      _ => tr('正在准备播放'),
    };
    _notify();
    PlaybackPlan? prepared;
    PlaybackPlan? retained;
    var installed = false;
    try {
      await _serialize(() async {
        if (!_current(ticket)) return;
        await saveProgress();
        if (!_current(ticket)) return;
        _openedIndex = -1;
        await player.stop();
        final previous = _plan;
        _plan = null;
        if (recovery == PlaybackRecoveryAction.alternative) {
          retained = previous;
        } else if (previous != null) {
          await _release(previous.session);
        }
      });
      if (!_current(ticket)) return;
      PlaybackPlan? claimed;
      if (retained == null && warmed == null && pending != null) {
        claimed = await pending;
        if (!_current(ticket)) {
          if (claimed != null) await _release(claimed.session);
          return;
        }
      }
      prepared = retained != null
          ? await _loader.fallback(retained!)
          : warmed != null
          ? await _loader.use(warmed)
          : claimed != null
          ? await _loader.use(claimed)
          : await _loader.load(
              detail.drama,
              detail.episodes[index],
              quality: _quality,
              online: _online,
            );
      if (prepared == null) return;
      final plan = prepared;
      await _serialize(() async {
        if (!_current(ticket)) {
          await _release(plan.session);
          return;
        }
        if (plan.url.isEmpty) throw AppFailure(tr('站源未返回播放地址，请重试'));
        await _configure(player, plan);
        await _limitCache(player, !_engaged);
        await _selectAudio(player, true);
        _plan = plan;
        installed = true;
        _acceptErrors = true;
        await player.open(
          Media(
            _mediaUrl(player, plan),
            httpHeaders: plan.headers,
            start: position > 0
                ? Duration(milliseconds: (position * 1000).round())
                : null,
            extras: {'tag': 'ep:$index:${++_queueSequence}'},
          ),
          play: _foreground && _playIntent,
        );
        if (!_current(ticket)) return;
        _openedIndex = index;
        _health.reset();
        await _setRate(_rate);
        if (!_current(ticket)) return;
        _loading = false;
        _notify();
        danmaku.setPlan(plan);
        _applyFeedDanmakuDefault(plan);
        _syncDanmaku();
      });
    } catch (error) {
      if (_current(ticket)) {
        if (prepared != null && identical(_plan, prepared)) {
          _acceptErrors = true;
          if (_canFallbackEngine) {
            await _fallbackEngine('open_exception');
          } else {
            _queueRecovery('open_exception');
          }
        } else {
          if (prepared != null) await _release(prepared.session);
          if (_current(ticket)) {
            final failure = _diagnostic(error);
            DiaryService.add('[Play] 无法播放：$failure');
            _loading = false;
            _localFailure = error is AppFailure && error.code == 'local_media';
            _loginRequired =
                error is AppFailure && error.code == 'source_login';
            _error = error is AppFailure
                ? error.message
                : tr('无法播放这一集，请重试或换一集。');
            _notify();
          }
        }
      } else if (prepared != null && !installed) {
        await _release(prepared.session);
      }
    } finally {
      if (warmed != null && !installed) await _release(warmed.session);
      if (retained != null) await _release(retained!.session);
    }
  }

  Future<void> _swap(int index, bool playWhenReady) async {
    final plan = _standbyPlan!;
    final next = _standby!;
    final previous = _player;
    final previousPlan = _plan;
    final volume = previous.state.volume;
    unawaited(saveProgress());
    _preloader.clear();
    final ticket = ++_generation;
    _seekSequence++;
    _seekWatchdog?.cancel();
    _pendingError = false;
    _errorTimer?.cancel();
    _health.reset();
    _recovery.reset();
    _playIntent = playWhenReady;
    _resumePosition = 0;
    _openedAt = 0;
    _index = index;
    _error = null;
    _localFailure = false;
    _loginRequired = false;
    _loading = false;
    _standbyPlan = null;
    _standbyIndex = -1;
    _standbyOpen = false;
    _player = next;
    _standby = previous;
    _plan = plan;
    _bind();
    _openedIndex = index;
    _acceptErrors = true;
    final stopping = previous.stop().catchError((Object _) {});
    if (previousPlan != null) unawaited(_release(previousPlan.session));
    danmaku.setPlan(plan);
    _applyFeedDanmakuDefault(plan);
    _notify();
    _syncDanmaku();
    try {
      await _limitCache(next, false);
      await next.setVolume(volume);
      await _setRate(_rate);
      await stopping;
      await _selectAudio(next, true);
      if (_current(ticket) && _foreground && _playIntent) await next.play();
      _armFirstFrameWatchdog(ticket);
    } catch (_) {
      if (_current(ticket)) _queueRecovery('open_exception');
    }
  }

  void _prime() {
    final next = _index + 1;
    if (_closed || !_preloader.ready || next >= detail.episodes.length) {
      return;
    }
    final queue = _queuePlayer;
    if (queue != null) {
      if (_queuedIndex >= 0 ||
          _sleepAtEpisodeEnd ||
          !ready ||
          _openedIndex != _index) {
        return;
      }
      final plan = _preloader.take(
        detail.drama,
        detail.episodes[next],
        quality: _quality,
        online: _online,
      );
      if (plan == null) return;
      final tag = 'ep:$next:${++_queueSequence}';
      _queuedIndex = next;
      _queuedPlan = plan;
      _queuedTag = tag;
      _queuedAt = DateTime.now();
      unawaited(
        queue
            .setNextItem(
              _mediaUrl(player, plan),
              headers: plan.headers,
              tag: tag,
            )
            .catchError((Object _) {
              if (_queuedTag == tag) _dropQueuedNext();
            }),
      );
      return;
    }
    final standby = _standby;
    if (standby == null || _standbyIndex >= 0) {
      return;
    }
    _standbyIndex = next;
    final plan = _preloader.take(
      detail.drama,
      detail.episodes[next],
      quality: _quality,
      online: _online,
    );
    if (plan == null) {
      _standbyIndex = -1;
      return;
    }
    _standbyPlan = plan;
    unawaited(_open(standby, plan));
  }

  void _handleQueueTransition(({String tag, bool auto}) event) {
    if (_closed || _queuedPlan == null || event.tag != _queuedTag) return;
    _commitQueuedTransition(
      index: _queuedIndex,
      playWhenReady: _playIntent,
      auto: event.auto,
    );
  }

  void _commitQueuedTransition({
    required int index,
    required bool playWhenReady,
    required bool auto,
  }) {
    final plan = _queuedPlan;
    if (plan == null || _closed) return;
    final previousPlan = _plan;
    if (auto) {
      unawaited(saveProgress());
    }
    _queuedPlan = null;
    _queuedIndex = -1;
    _queuedTag = '';
    _preloader.clear();
    ++_generation;
    _seekSequence++;
    _seekWatchdog?.cancel();
    _pendingError = false;
    _errorTimer?.cancel();
    _health.reset();
    _recovery.reset();
    _playIntent = playWhenReady;
    _resumePosition = 0;
    _openedAt = 0;
    _index = index;
    _openedIndex = index;
    _error = null;
    _localFailure = false;
    _loginRequired = false;
    _loading = false;
    _plan = plan;
    _acceptErrors = true;
    if (previousPlan != null) unawaited(_release(previousPlan.session));
    danmaku.setPlan(plan);
    _applyFeedDanmakuDefault(plan);
    _notify();
    _syncDanmaku();
    _armFirstFrameWatchdog(_generation);
  }

  void _dropQueuedNext() {
    final plan = _queuedPlan;
    final hadQueued =
        _queuedIndex >= 0 || plan != null || _queuedTag.isNotEmpty;
    _queuedPlan = null;
    _queuedIndex = -1;
    _queuedTag = '';
    if (hadQueued) {
      unawaited(_queuePlayer?.clearNextItem().catchError((Object _) {}));
    }
    if (plan != null) unawaited(_release(plan.session));
  }

  Future<void> _open(Player standby, PlaybackPlan plan) async {
    try {
      await _configure(standby, plan);
      await _limitCache(standby, true);
      await _selectAudio(standby, false);
      await standby.open(
        Media(plan.url, httpHeaders: plan.headers),
        play: false,
      );
    } catch (_) {
      if (identical(_standbyPlan, plan)) _dropStandby();
      return;
    }
    if (_closed || !identical(_standbyPlan, plan)) return;
    _standbyOpen = true;
    _standbyAt = DateTime.now();
    _notify();
  }

  void _dropStandby() {
    _cancelStandbyIdle();
    final plan = _standbyPlan;
    final opened = _standbyOpen || plan != null;
    _standbyPlan = null;
    _standbyIndex = -1;
    _standbyOpen = false;
    if (opened) unawaited(_standby?.stop().catchError((Object _) {}));
    if (plan != null) unawaited(_release(plan.session));
  }

  Future<void> _limitCache(Player target, bool limited) async {
    final platform = target.platform;
    if (platform is! NativePlayer) return;
    await platform.setProperty(
      'demuxer-max-bytes',
      '${(limited ? 4 : 32) * 1024 * 1024}',
    );
  }

  Future<int?> networkSpeed() async {
    final platform = player.platform;
    if (_closed || local) return null;
    if (platform is! NativePlayer && platform is! SeamlessQueuePlayer) {
      return null;
    }
    if (_speedReading || _loading || !_foreground || !player.state.playing) {
      return _networkSpeed;
    }
    final resumeAt = _speedResumeAt;
    if (resumeAt != null) {
      final progressed =
          player.state.position > resumeAt + const Duration(milliseconds: 500);
      if (!progressed && DateTime.now().isBefore(_speedResumeDeadline!)) {
        return _networkSpeed;
      }
      _speedResumeAt = null;
      _speedResumeDeadline = null;
    }
    if (player.state.buffering) return _networkSpeed;
    _speedReading = true;
    try {
      final int? speed;
      if (platform is SeamlessQueuePlayer) {
        speed = await (platform as SeamlessQueuePlayer)
            .networkSpeedBytesPerSecond();
      } else {
        final value = await (platform as NativePlayer).getProperty(
          'cache-speed',
        );
        speed = double.tryParse(value)?.round();
      }
      if (speed != null) _networkSpeed = speed;
      return _networkSpeed;
    } catch (_) {
      return _networkSpeed;
    } finally {
      _speedReading = false;
    }
  }

  Future<void> _selectAudio(Player target, bool enabled) async {
    final platform = target.platform;
    if (platform is! NativePlayer || !Platform.isIOS) return;
    await platform.setProperty('aid', enabled ? 'auto' : 'no');
  }

  Future<void> _fallbackEngine(String reason) async {
    final create = _nativeFallback;
    if (_closed || _engineFellBack || create == null || _queuePlayer == null) {
      return;
    }
    _engineFellBack = true;
    _acceptErrors = false;
    _pendingError = false;
    _errorTimer?.cancel();
    final position = currentPosition;
    final plan = _plan;
    final previous = _player;
    DiaryService.add('[Play] ExoPlayer 播放失败（$reason），改用 mpv 继续播放');
    _dropQueuedNext();
    _dropStandby();
    final next = create();
    _player = next;
    _bind();
    _notify();
    try {
      await next.setVolume(_unmutedVolume);
      if (plan != null) {
        await _configure(next, plan);
        await _limitCache(next, !_engaged);
        if (!_closed && _playIntent) {
          await next.open(
            Media(
              _mediaUrl(next, plan),
              httpHeaders: plan.headers,
              start: position > 0
                  ? Duration(milliseconds: (position * 1000).round())
                  : null,
            ),
            play: _foreground,
          );
          _openedIndex = _index;
          _health.reset();
          await _setRate(_rate);
          danmaku.setPlan(plan);
          _applyFeedDanmakuDefault(plan);
          _syncDanmaku();
        }
      }
    } catch (_) {
      if (!_closed) {
        _acceptErrors = true;
        _queueRecovery('engine_fallback');
      }
    } finally {
      unawaited(previous.dispose().catchError((Object _) {}));
    }
    if (_closed) return;
    _acceptErrors = true;
    _notify();
  }

  void start(int index, {double position = 0}) {
    if (!_usable) return;
    final wasEngaged = _engaged;
    _engaged = true;
    if (index != _index ||
        (position - _openedAt).abs() > .5 ||
        _error != null) {
      unawaited(play(index, position: position));
      return;
    }
    _playIntent = true;
    if (!wasEngaged) unawaited(_limitCache(player, false));
    if (ready) unawaited(player.play());
    _notify();
  }

  Future<void> retry() =>
      play(_index, position: currentPosition, playWhenReady: true);

  Future<void> retryFromStart() => play(_index);

  Future<void> switchOnline() {
    _online = true;
    return retry();
  }

  Future<bool> next() async {
    if (hasNext) {
      await play(_index + 1);
      return true;
    }
    // 常规播放器本季最后一集：手动「下一集」跳下一季第一集。
    if (detail.nextSeason != null && !_advancingSeason) {
      await _playNextSeason();
      return true;
    }
    return false;
  }

  Future<bool> previous() async {
    if (!hasPrevious) return false;
    await play(_index - 1);
    return true;
  }

  /// 切换播放/暂停。[wantPlaying] 传入时按明确目标播放或暂停（画中画、系统
  /// 打断恢复等外部明确意图使用），不再依赖可能陈旧的 [player.state.playing]
  /// 翻转：音频会话被其他 App 打断后 mpv 的 pause 属性可能仍是 false（在播
  /// 但无声），翻转会把「点播放」变成暂停，正是画中画按钮点了无效的根因。
  /// 不传 [wantPlaying] 时行为与原来完全一致，其余调用点（双击/锁屏/媒体键
  /// 等）不受影响。
  void togglePlayback({bool? wantPlaying}) {
    if (!_usable || !ready) return;
    final explicit = wantPlaying != null;
    endBoost();
    final target = wantPlaying ?? !player.state.playing;
    _playIntent = target;
    _health.reset();
    if (target) {
      _cancelStandbyIdle();
      final paused = _takePausedSeconds();
      if (paused >= 5) DiaryService.add('[Play] 恢复播放，已暂停 $paused 秒');
      if (!local && paused >= 5) _armResumeWatchdog();
      _holdNetworkSpeed();
    } else {
      _cancelResumeWatchdog();
      _pausedSince = DateTime.now();
      _scheduleStandbyIdle();
    }
    if (target && player.state.completed) {
      unawaited(play(_index));
      return;
    }
    if (explicit && target) {
      // 画中画点「播放」明确意图。打断时原生层（PictureInPicture.audioSessionInterrupted）
      // 已下发明确 pause 让 mpv 真正暂停，底层不再是 state.playing=true 但音频已停的
      // 「假播放态」；setPlaying(true) 又会先 setActive(true) 抢回被 deactivate 的会话。
      // 因此幂等 play() 就能真正出声，一次点按即恢复。
      _staleAudio = false;
      unawaited(player.play());
    } else if (explicit) {
      // 画中画点「暂停」：明确暂停即可，幂等。
      unawaited(player.pause());
    } else if (target && _staleAudio) {
      _staleAudio = false;
      final position = player.state.position;
      if (player.state.duration > Duration.zero && position > Duration.zero) {
        unawaited(
          player
              .seek(position)
              .then(
                (_) => player.state.playing
                    ? Future<void>.value()
                    : player.playOrPause(),
              )
              .catchError((Object _) {}),
        );
      } else {
        unawaited(player.playOrPause());
      }
    } else {
      unawaited(player.playOrPause());
    }
    if (!target) unawaited(saveProgress());
    _syncDanmaku();
    _notify();
  }

  int _takePausedSeconds() {
    final since = _pausedSince;
    _pausedSince = null;
    if (since == null) return 0;
    return DateTime.now().difference(since).inSeconds;
  }

  void _armResumeWatchdog() {
    _cancelResumeWatchdog();
    final position = player.state.position;
    _resumeTimer = Timer(const Duration(seconds: 5), () {
      _resumeTimer = null;
      if (_closed || !_playIntent) return;
      if (player.state.position > position) return;
      DiaryService.add('[Play] 恢复后 5 秒没有进展，重新加载当前集');
      unawaited(_reviveCurrent());
    });
  }

  void _cancelResumeWatchdog() {
    _resumeTimer?.cancel();
    _resumeTimer = null;
  }

  /// 是否为实体 iPad：iOS + 最短边达到平板阈值（600）。
  /// 与 playback_page.dart / landscape_player_page.dart 里的 isPad 判定一致；
  /// iPhone 横竖屏最短边恒 < 600，永不命中，保证本修复不影响 iPhone。
  bool get _isPhysicalPad {
    if (!Platform.isIOS) return false;
    final view = PlatformDispatcher.instance.views.isEmpty
        ? null
        : PlatformDispatcher.instance.views.first;
    if (view == null) return false;
    final size = view.physicalSize / view.devicePixelRatio;
    return size.shortestSide >= 600;
  }

  /// 无缝切集（standby 换集 / 队列推进）后，新集偶尔停在首帧不推进：
  /// open 成功、意图在播，但底层播放器未真正开始解码，画面/进度冻结，
  /// 手动拖一次进度条即恢复。这里在切集后短时间检测：若到点仍卡在 position 0，
  /// 就用一次极小 seek（等价于手动拉进度条）唤醒解码。
  /// 严格限域 iPad；iPhone 直接返回，行为逐字节不变。
  void _armFirstFrameWatchdog(int ticket) {
    if (!_isPhysicalPad) return;
    _firstFrameWatchdog?.cancel();
    _firstFrameWatchdog = Timer(const Duration(milliseconds: 1200), () {
      _firstFrameWatchdog = null;
      if (_closed || ticket != _generation) return;
      if (!_foreground || !_playIntent || _loading || _error != null) return;
      if (_openedIndex != _index) return;
      final state = player.state;
      // 已在推进、缓冲中或已渲染出画面则无需干预；只救真正卡在首帧的情况。
      if (state.position > Duration.zero || state.buffering) return;
      // seek 到极小但非零位置（seek(0) 在原地多为 no-op，无法唤醒解码），
      // 等价于用户手动往前拉一下进度条；若该集短于该位置则退回 0。
      final target = state.duration > const Duration(milliseconds: 500)
          ? const Duration(milliseconds: 250)
          : Duration.zero;
      DiaryService.add('[Play] 切集后首帧停滞，自动 seek 唤醒（iPad）');
      unawaited(
        player
            .seek(target)
            .then(
              (_) =>
                  player.state.playing ? Future<void>.value() : player.play(),
            )
            .catchError((Object _) {}),
      );
    });
  }

  void _cancelFirstFrameWatchdog() {
    _firstFrameWatchdog?.cancel();
    _firstFrameWatchdog = null;
  }

  Future<void> _reviveCurrent() =>
      _reopen(Duration(milliseconds: (_resumePosition * 1000).round()));

  Future<void> _reopen(Duration target) async {
    final position = target.inMilliseconds / 1000;
    final plan = _plan;
    if (plan == null || plan.local || plan.url.isEmpty) {
      if (!local) await play(_index, position: position);
      return;
    }
    try {
      _health.reset();
      _staleAudio = false;
      await player.open(
        Media(
          _mediaUrl(player, plan),
          httpHeaders: plan.headers,
          start: position > 0
              ? Duration(milliseconds: (position * 1000).round())
              : null,
          extras: {'tag': 'ep:$_index:${++_queueSequence}'},
        ),
        play: _foreground && _playIntent,
      );
      _dropQueuedNext();
      _openedIndex = _index;
    } catch (_) {
      if (_closed) return;
      await play(_index, position: position);
    }
  }

  void _scheduleStandbyIdle() {
    _cancelStandbyIdle();
    if (_standby == null) return;
    _standbyIdleTimer = Timer(const Duration(minutes: 1), () {
      _standbyIdleTimer = null;
      if (_closed || _playIntent || _standbyIndex < 0) return;
      _dropStandby();
    });
  }

  void _cancelStandbyIdle() {
    _standbyIdleTimer?.cancel();
    _standbyIdleTimer = null;
  }

  Future<bool> seekTo(Duration target) async {
    if (!_usable || !ready) return false;
    _cancelResumeWatchdog();
    _cancelFirstFrameWatchdog();
    final ticket = ++_seekSequence;
    final generation = _generation;
    danmaku.beginSeek();
    var succeeded = false;
    try {
      await player.seek(target);
      succeeded = true;
    } catch (error) {
      DiaryService.add('[Play] 跳转失败 目标=${target.inSeconds}s：$error');
    } finally {
      if (!_closed && ticket == _seekSequence && generation == _generation) {
        danmaku.endSeek(succeeded ? target : player.state.position);
      }
    }
    if (succeeded && ticket == _seekSequence) {
      _watchSeek(target);
    }
    return succeeded;
  }

  void _watchSeek(Duration target) {
    _seekWatchdog?.cancel();
    final ticket = _seekSequence;
    Duration? settled;
    _seekWatchdog = Timer(const Duration(milliseconds: 2500), () {
      if (!_seekWatchStillValid(ticket)) return;
      settled = player.state.position;
      _seekWatchdog = Timer(const Duration(milliseconds: 2500), () {
        _seekWatchdog = null;
        if (!_seekWatchStillValid(ticket)) return;
        final position = player.state.position;
        if ((position - target).abs() <= const Duration(seconds: 2)) return;
        if (position > settled! + const Duration(milliseconds: 800)) return;
        DiaryService.add(
          '[Play] 跳转未生效 目标=${target.inSeconds}s '
          '位置=${position.inSeconds}s，重新打开当前线路',
        );
        unawaited(_reopen(target));
      });
    });
  }

  bool _seekWatchStillValid(int ticket) =>
      !_closed &&
      ticket == _seekSequence &&
      _playIntent &&
      _foreground &&
      !_loading &&
      _error == null;

  Duration? seekBy(int seconds) {
    final duration = player.state.duration;
    if (!ready || duration <= Duration.zero) return null;
    final target = Duration(
      milliseconds: (player.state.position.inMilliseconds + seconds * 1000)
          .clamp(0, duration.inMilliseconds),
    );
    unawaited(seekTo(target));
    return target;
  }

  Future<void> _setRate(double value) {
    _rates = _rates
        .catchError((Object _) {})
        .then((_) => player.setRate(value));
    return _rates.catchError((Object _) {});
  }

  void beginBoost() {
    if (!ready || _boostTimer != null || _boosting) return;
    _boostTimer = Timer(const Duration(milliseconds: 350), () {
      _boostTimer = null;
      if (_closed ||
          !ready ||
          !player.state.playing ||
          player.state.completed) {
        return;
      }
      _boosting = true;
      unawaited(_setRate(_rate));
      _notify();
    });
  }

  void holdBoost() {
    if (!_usable || _boosting) return;
    _boostTimer?.cancel();
    _boostTimer = null;
    _boosting = true;
    unawaited(_setRate(_rate));
    _notify();
  }

  void setBoostLocked(bool locked) {
    if (_boostLocked == locked) return;
    if (locked) {
      holdBoost();
      _boostLocked = true;
      _notify();
    } else {
      _boostLocked = false;
      endBoost();
      _notify();
    }
  }

  void setLocked(bool locked) {
    if (_locked == locked) return;
    _locked = locked;
    _notify();
  }

  bool endBoost() {
    if (_boostLocked) return false;
    final boosted = _boosting;
    _boostTimer?.cancel();
    _boostTimer = null;
    _boosting = false;
    if (boosted) {
      unawaited(_setRate(_speed));
      _notify();
    }
    return boosted;
  }

  void setVolume(double value) {
    final volume = value.clamp(0.0, 100.0);
    if (volume > 0) {
      _unmutedVolume = volume;
      _volumeTimer?.cancel();
      _volumeTimer = Timer(const Duration(milliseconds: 500), _saveVolume);
    }
    _applyVolume(volume);
  }

  void _saveVolume() {
    _volumeTimer = null;
    unawaited(store.setPlayerVolume(_unmutedVolume).catchError((Object _) {}));
  }

  void _applyVolume(double volume) {
    if (!player.state.playing) _staleAudio = true;
    unawaited(player.setVolume(volume));
  }

  double changeVolume(double delta) {
    final volume = (player.state.volume + delta).clamp(0.0, 100.0);
    setVolume(volume);
    return volume;
  }

  double toggleMute() {
    final current = player.state.volume;
    if (current > 0) _unmutedVolume = current;
    final target = current > 0 ? 0.0 : _unmutedVolume;
    _applyVolume(target);
    return target;
  }

  Future<void> _savePreferences(PlaybackPreferences preferences) async {
    if (!_usable) throw StateError(tr('当前用户已变更'));
    await store.setPlaybackPreferences(preferences);
    if (!_usable) throw StateError(tr('当前用户已变更'));
  }

  Future<void> setSpeed(double value) async {
    if (value == _speed) return;
    await _savePreferences(_preferences.copyWith(speed: value));
    _speed = value;
    _notify();
    if (!_boosting) await _setRate(value);
  }

  Future<void> setVideoFit(VideoFit value) async {
    if (value == _videoFit) return;
    final previous = _videoFit;
    _videoFit = value;
    _notify();
    try {
      await _savePreferences(_preferences);
    } catch (_) {
      if (_videoFit == value) {
        _videoFit = previous;
        _notify();
      }
      rethrow;
    }
  }

  /// 控制栏附加按钮：投屏 / 画中画 / 都不显示。
  Future<void> setActionButton(PlayerActionButton value) async {
    await _savePreferences(_preferences.copyWith(actionButton: value));
    _notify();
  }

  Future<void> setQuality(int value) async {
    if (value == _quality) return;
    await _savePreferences(_preferences.copyWith(quality: value));
    _quality = value;
    _preloader.clear();
    _notify();
    if (_plan?.local == true) return;
    await play(
      _index,
      position: currentPosition,
      playWhenReady: _error != null || player.state.playing,
    );
  }

  /// 推荐沉浸刷剧：按本集是否带弹幕数据决定弹幕默认开关。
  /// 有弹幕（plan 带 session + danmakuId）→ 默认开；没有 → 默认关。
  /// 仅在本 session 未被用户手动切过弹幕时生效，且不写回全局偏好，
  /// 避免污染常规播放器；切剧后新 session 会重新按本剧计算默认值。
  void _applyFeedDanmakuDefault(PlaybackPlan? plan) {
    if (_closed || !feedMode || _feedDanmakuTouched) return;
    final hasDanmaku =
        plan != null && plan.session.isNotEmpty && plan.danmakuId.isNotEmpty;
    if (_danmakuEnabled == hasDanmaku) return;
    _danmakuEnabled = hasDanmaku;
    danmaku.setEnabled(hasDanmaku);
    _notify();
  }

  Future<void> toggleDanmaku() async {
    if (!danmakuSupported) return;
    final enabled = !_danmakuEnabled;
    _feedDanmakuTouched = true;
    await _savePreferences(_preferences.copyWith(danmaku: enabled));
    _danmakuEnabled = enabled;
    danmaku.setEnabled(enabled);
    _syncDanmaku();
    _notify();
  }

  Future<void> setDanmakuScale(double value) async {
    final scale = value.clamp(danmakuScaleMin, danmakuScaleMax);
    await _savePreferences(_preferences.copyWith(danmakuScale: scale));
    _notify();
  }

  Future<void> setDanmakuColor(int value) async {
    await _savePreferences(_preferences.copyWith(danmakuColor: value));
    _notify();
  }

  Future<void> setDanmakuOpacity(double value) async {
    final opacity = value.clamp(.1, 1.0);
    await _savePreferences(_preferences.copyWith(danmakuOpacity: opacity));
    _notify();
  }

  Future<void> setDanmakuBold(bool value) async {
    await _savePreferences(_preferences.copyWith(danmakuBold: value));
    _notify();
  }

  Future<void> setDanmakuStroke(double value) async {
    final stroke = value.clamp(danmakuStrokeMin, danmakuStrokeMax);
    await _savePreferences(_preferences.copyWith(danmakuStroke: stroke));
    _notify();
  }

  Future<void> setDanmakuShadow(double value) async {
    final shadow = value.clamp(danmakuShadowMin, danmakuShadowMax);
    await _savePreferences(_preferences.copyWith(danmakuShadow: shadow));
    _notify();
  }

  Future<void> setDanmakuSpeed(double value) async {
    final speed = value.clamp(danmakuSpeedMin, danmakuSpeedMax);
    await _savePreferences(_preferences.copyWith(danmakuSpeed: speed));
    _notify();
  }

  Future<void> setDanmakuCoverage(DanmakuCoverage value) async {
    await _savePreferences(_preferences.copyWith(danmakuCoverage: value));
    _notify();
  }

  Future<void> setDanmakuMerge(DanmakuMerge value) async {
    await _savePreferences(_preferences.copyWith(danmakuMerge: value));
    _notify();
  }

  Future<void> setDanmakuWords(List<String> words) async {
    final normalized = normalizeDanmakuWords(words);
    await _savePreferences(_preferences.copyWith(danmakuWords: normalized));
    _notify();
  }

  Future<void> setBackgroundPlayback(bool value) async {
    if (value == _backgroundPlayback) return;
    // 后台播放与自动画中画互斥：开启后台播放必须清掉自动画中画，否则
    // autoPictureInPicture 残留 true，划掉应用仍会被系统自动拉起画中画。
    await _savePreferences(
      _preferences.copyWith(
        backgroundPlayback: value,
        autoPictureInPicture: value ? false : null,
      ),
    );
    _notify();
  }

  /// 设置「离开应用后」的播放方式，与设置页的三选一保持同一份偏好。
  /// 两个开关互斥：[background] 与 [pip] 只会有一个为 true；两者都 false
  /// 即为「离开即暂停」。供播放器「播放设置」弹窗调用，状态与设置页自动同步。
  Future<void> setLeaveBehavior({
    required bool background,
    required bool pip,
  }) async {
    final prefs = _preferences;
    if (background == prefs.backgroundPlayback &&
        pip == prefs.autoPictureInPicture) {
      return;
    }
    await _savePreferences(
      prefs.copyWith(backgroundPlayback: background, autoPictureInPicture: pip),
    );
    _notify();
  }

  /// 取当前集的可播线路，供「播放器分发」使用。
  /// 重新解析一次以拿到未过期地址与请求头；失败时回退到当前 plan。
  Future<PlayLine> currentPlayLine() async {
    PlaybackPlan? plan;
    try {
      plan = await _loader.load(
        detail.drama,
        detail.episodes[index],
        quality: _quality,
        online: _online,
      );
    } catch (_) {
      plan = null;
    }
    final effective = plan ?? _plan;
    final url = effective?.decryptedOrRawUrl ?? '';
    final headers = effective?.headers ?? const <String, String>{};
    return PlayLine(
      url: url,
      requiresHeaders: headers.isNotEmpty,
      headers: headers,
    );
  }

  /// 取当前集的可播线路，供「播放设置 → 播放器」入口分发给外部播放器。
  ///
  /// 与 [currentPlayLine] 的关键区别：这里走 resolveExternal 新建一条独立
  /// Go 桥会话，不复用内置播放器正在用的那条。否则用户先在 App 内播放、
  /// 再从播放设置切外部播放器时，交给外部播放器的桥地址就是内置会话本身；
  /// 一退后台 setForeground(false) pause 内置会话，Lumenic 按同一地址逐片
  /// 取流就会拿到 410/404（iPad 上报 4XX，iPhone 走的是点播放直分发主链路，
  /// 本就独立会话，所以正常）。与 handoffToExternalPlayer 主链路保持一致。
  Future<PlayLine> externalPlayLine() async {
    final loader = PlaybackLoader(repository);
    final plan = await loader.loadExternal(
      detail.drama,
      episode,
      quality: quality,
    );
    final url = plan?.decryptedOrRawUrl ?? '';
    final headers = plan?.headers ?? const <String, String>{};
    return PlayLine(
      url: url,
      requiresHeaders: headers.isNotEmpty,
      headers: headers,
    );
  }

  void setForeground(bool visible) {
    if (_closed) return;
    _setVisible(visible);
    final foreground = visible || _backgroundPlayback;
    if (_foreground == foreground) return;
    DiaryService.add(foreground ? '[Play] 应用回到前台' : '[Play] 应用不可见，暂停播放');
    _foreground = foreground;
    _health.reset();
    _sync();
    if (!foreground) {
      endBoost();
      _playIntentBeforeBackground = _playIntent;
      _leftForegroundAt = DateTime.now();
      _playIntent = false;
      _pausedSince = DateTime.now();
      _cancelResumeWatchdog();
      _cancelFirstFrameWatchdog();
      _cancelStandbyIdle();
      _dropStandby();
      _dropQueuedNext();
      _preloader.clear();
      unawaited(player.pause());
      unawaited(saveProgress());
      _notify();
    } else {
      _holdNetworkSpeed();
      if (_pendingError) {
        _queueRecovery('foreground_pending_error');
      } else {
        _resumeInterruptedLoad();
      }
    }
  }

  /// 切后台回来时当前集还在解析，或刚以超时错误收场：直接重开当前集。
  /// 后台挂起会让在途请求断开，等原请求只会等到超时；重开后 Go 层缓存命中
  /// 时也能很快返回。短暂切出则保留进行中的请求不动。
  void _resumeInterruptedLoad() {
    final leftAt = _leftForegroundAt;
    _leftForegroundAt = null;
    final playWhenReady = _playIntentBeforeBackground;
    _playIntentBeforeBackground = false;
    if (_closed || leftAt == null) return;
    final away = DateTime.now().difference(leftAt);
    if (away < backgroundReloadAfter) return;
    final failed = _error != null && !_localFailure && !_loginRequired;
    if (!_loading && !failed) return;
    if (_index < 0 || _index >= detail.episodes.length) return;
    DiaryService.add(
      '[Play] 后台停留 ${away.inSeconds} 秒，重新加载第 ${_index + 1} 集'
      '${failed ? '（上次加载失败）' : '（仍在加载）'}',
    );
    unawaited(
      play(_index, position: _resumePosition, playWhenReady: playWhenReady),
    );
  }

  void _setVisible(bool visible) {
    if (_visible == visible) return;
    _visible = visible;
    if (!visible && _backgroundPlayback) {
      DiaryService.add('[Play] 应用不可见，后台继续播放');
    }
    if (!Platform.isIOS) return;
    if (visible) {
      _dropStandby();
      _preloader.clear();
    }
    for (final target in [_player, ?_standby]) {
      final platform = target.platform;
      if (platform is! NativePlayer) continue;
      unawaited(
        platform
            .setProperty('vid', _videoHidden ? 'no' : 'auto')
            .catchError((Object _) {}),
      );
    }
  }

  /// 推荐沉浸刷剧点进全屏后调用：把当前剧纳入观看历史。
  /// 刷剧态默认不记历史；点全屏代表用户开始「认真看」这部剧，
  /// 打开历史记录并立即落一条（即使进度为 0），后续照常随播放更新。
  Future<void> beginHistoryRecording() async {
    if (recordHistory) return;
    recordHistory = true;
    if (_openedIndex >= 0 && store.profileEpoch == _epoch) {
      final position = player.state.position.inMilliseconds / 1000;
      final duration = player.state.duration.inMilliseconds / 1000;
      final entry = WatchEntry(
        drama: repository.catalogUpdates.current(detail.drama),
        episode: detail.episodes[_openedIndex].number,
        position: position < 0 ? 0 : position,
        duration: duration,
        updatedAt: DateTime.now(),
      );
      try {
        await store.saveWatch(entry, quiet: true);
        _savedProgressKey =
            '${detail.drama.id}:$_openedIndex:$position:$duration';
        _savedQuietly = true;
        _saveWarning = null;
      } catch (_) {
        _saveWarning = tr('观看进度尚未保存，请检查存储空间后重试。');
      }
    }
    _notify();
  }

  Future<void> saveProgress({bool quiet = false}) async {
    if (!recordHistory) return;
    if (!_engaged || _openedIndex < 0 || store.profileEpoch != _epoch) return;
    final position = player.state.position.inMilliseconds / 1000;
    final duration = player.state.duration.inMilliseconds / 1000;
    if (position < .1) return;
    final key = '${detail.drama.id}:$_openedIndex:$position:$duration';
    if (_savedProgressKey == key &&
        _saveWarning == null &&
        (quiet || !_savedQuietly)) {
      return;
    }
    final entry = WatchEntry(
      drama: repository.catalogUpdates.current(detail.drama),
      episode: detail.episodes[_openedIndex].number,
      position: position,
      duration: duration,
      updatedAt: DateTime.now(),
    );
    try {
      await store.saveWatch(entry, quiet: quiet);
      _savedProgressKey = key;
      _savedQuietly = quiet;
      if (_saveWarning != null) {
        _saveWarning = null;
        _notify();
      }
    } catch (_) {
      if (_saveWarning == null) {
        _saveWarning = tr('观看进度尚未保存，请检查存储空间后重试。');
        _notify();
      }
    }
  }

  @override
  void dispose() {
    unawaited(saveProgress());
    _closed = true;
    _generation++;
    store.removeListener(_accessChanged);
    store.removeListener(_syncDanmakuOptions);
    store.removeListener(_syncMedia);
    store.removeListener(_syncLeaveBehavior);
    MediaControls.instance.release(this);
    _saveTimer?.cancel();
    _healthTimer?.cancel();
    _errorTimer?.cancel();
    _boostTimer?.cancel();
    _stallTimer?.cancel();
    _seekWatchdog?.cancel();
    _volumeTimer?.cancel();
    _sleepTimer?.cancel();
    _standbyIdleTimer?.cancel();
    _resumeTimer?.cancel();
    _firstFrameWatchdog?.cancel();
    if (_volumeTimer != null) _saveVolume();
    for (final subscription in _subscriptions) {
      unawaited(subscription.cancel());
    }
    for (final subscription in _mpvLogSubscriptions) {
      unawaited(subscription.cancel());
    }
    danmaku.dispose();
    _preloader.dispose();
    final session = _plan?.session ?? '';
    unawaited(_release(session));
    final standbyPlan = _standbyPlan;
    if (standbyPlan != null) unawaited(_release(standbyPlan.session));
    final queuedPlan = _queuedPlan;
    if (queuedPlan != null) unawaited(_release(queuedPlan.session));
    final standby = _standby;
    unawaited(_loader.close().catchError((Object _) {}));
    unawaited(
      _operations.catchError((Object _) {}).then((_) async {
        await _rates.catchError((Object _) {});
        await player.dispose();
        await standby?.dispose();
      }),
    );
    super.dispose();
  }
}
