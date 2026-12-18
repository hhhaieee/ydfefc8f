import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';

import '../../airplay.dart';
import '../../app_device.dart';
import '../../app_language.dart';
import '../../core_bridge.dart';
import '../../media_controls.dart';
import '../../models.dart';
import '../../playback_session.dart';
import 'playback_sheets.dart';
import 'player_surface.dart' show formatClock;

// DLNA 投屏走 Go 层的本机 HTTP 流服务（电视自行拉流），跨平台可用。
// iOS 同样支持：需导弹幕和观看进度由本机应用中转，投屏期间请保持应用在前台。
bool get castSupported => true;

Future<void> startCast(BuildContext context, PlaybackSession session) async {
  session.pause();
  final navigator = Navigator.of(context);
  final outerContext = context;
  CastDevice? picked;
  await showPlayerSheet(
    context,
    (context) => _CastDevices(
      repository: session.repository,
      onPick: (device) {
        picked = device;
        Navigator.pop(context);
      },
      onAirPlay: Platform.isIOS
          ? () {
              Navigator.pop(context);
              if (navigator.mounted) {
                unawaited(startAirPlay(outerContext, session));
              }
            }
          : null,
    ),
  );
  final device = picked;
  if (device == null || !navigator.mounted) return;
  final result = await navigator.push<(int, double)>(
    MaterialPageRoute(
      builder: (_) => CastPage(session: session, device: device),
    ),
  );
  if (result == null) return;
  final (index, position) = result;
  if (index != session.index ||
      (position - session.currentPosition).abs() > 2) {
    unawaited(session.play(index, position: position, playWhenReady: false));
  }
}

/// iOS 系统隔空播放：片源经本机流服务转成局域网地址，交给系统 AVPlayer，
/// 用系统自带的隔空播放按钮弹出设备面板，投到 Apple TV 等 AirPlay 设备。
Future<void> startAirPlay(BuildContext context, PlaybackSession session) async {
  session.pause();
  final navigator = Navigator.of(context);
  try {
    final resolved = await session.repository.airplayURL(
      session.detail.drama,
      session.detail.episodes[session.index],
      quality: session.quality,
      position: session.currentPosition,
    );
    if (resolved.url.isEmpty) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(tr('无法获取播放地址，请稍后重试'))),
        );
      }
      return;
    }
    if (!navigator.mounted) return;
    final position = await navigator.push<double>(
      MaterialPageRoute(
        builder: (_) => AirPlayPage(
          session: session,
          url: resolved.url,
          title: resolved.title,
        ),
      ),
    );
    if (position != null &&
        (position - session.currentPosition).abs() > 2) {
      unawaited(session.play(session.index, position: position, playWhenReady: false));
    }
  } catch (error) {
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('${tr('系统隔空播放失败')}：$error')),
      );
    }
  }
}

class _CastDevices extends StatefulWidget {
  const _CastDevices({
    required this.repository,
    required this.onPick,
    this.onAirPlay,
  });
  final AppRepository repository;
  final ValueChanged<CastDevice> onPick;
  final VoidCallback? onAirPlay;

  @override
  State<_CastDevices> createState() => _CastDevicesState();
}

class _CastDevicesState extends State<_CastDevices> {
  List<CastDevice> _devices = const [];
  bool _searching = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    unawaited(_search());
  }

  Future<void> _search() async {
    if (_searching) return;
    setState(() {
      _searching = true;
      _error = null;
    });
    // iOS 14+：先触发本地网络授权弹窗，否则 Go 层 SSDP 多播会被系统静默丢弃。
    await AppDevice.requestLocalNetwork();
    try {
      final devices = await widget.repository.castDevices();
      if (mounted) setState(() => _devices = devices);
    } catch (error) {
      if (mounted) setState(() => _error = '$error');
    }
    if (mounted) setState(() => _searching = false);
  }

  Widget _message(String text) => Center(
    child: Padding(
      padding: const EdgeInsets.all(24),
      child: Text(text, textAlign: TextAlign.center),
    ),
  );

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      SheetHeader(
        children: [
          Expanded(child: Text(tr('选择投屏设备'), style: sheetTitle)),
          IconButton(
            onPressed: _searching ? null : _search,
            icon: const Icon(Icons.refresh_rounded),
            tooltip: tr('重新搜索'),
          ),
          IconButton(
            onPressed: () => Navigator.pop(context),
            icon: const Icon(Icons.close_rounded),
            tooltip: tr('关闭'),
          ),
        ],
      ),
      if (widget.onAirPlay != null && !_searching)
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
          child: FilledButton.tonalIcon(
            onPressed: () => widget.onAirPlay?.call(),
            icon: const Icon(Icons.cast_rounded),
            label: Text(tr('使用系统隔空播放（Apple TV 等）')),
          ),
        ),
      Expanded(
        child: _searching
            ? const Center(child: CircularProgressIndicator())
            : _error != null
            ? _message(_error!)
            : _devices.isEmpty
            ? _message(tr('没有找到 DLNA 设备。\nApple TV 请用上方「系统隔空播放」；其他电视请确认已开启 DLNA 并与本机同一 Wi-Fi。'))
            : ListView(
                children: [
                  for (final device in _devices)
                    ListTile(
                      leading: const Icon(Icons.tv_rounded),
                      title: Text(device.name),
                      onTap: () => widget.onPick(device),
                    ),
                ],
              ),
      ),
    ],
  );
}

class CastPage extends StatefulWidget {
  const CastPage({super.key, required this.session, required this.device});
  final PlaybackSession session;
  final CastDevice device;

  @override
  State<CastPage> createState() => _CastPageState();
}

class _CastPageState extends State<CastPage> {
  late int _index = widget.session.index;
  Timer? _timer;
  Future<void> _pending = Future.value();
  String _state = 'loading';
  String? _error;
  double? _drag;
  double _position = 0;
  double _duration = 0;
  int _ticks = 0;
  int _failures = 0;
  bool _busy = false;
  bool _started = false;
  bool _played = false;
  bool _polling = false;
  bool _leaving = false;
  bool _intent = true;

  PlaybackSession get _session => widget.session;
  List<Episode> get _episodes => _session.detail.episodes;

  @override
  void initState() {
    super.initState();
    _timer = Timer.periodic(const Duration(seconds: 1), (_) => _poll());
    _play(_index, position: _session.currentPosition);
  }

  @override
  void dispose() {
    _timer?.cancel();
    MediaControls.instance.release(this);
    if (!_leaving) {
      unawaited(
        _session.repository.castControl('stop').catchError((Object _) {}),
      );
    }
    super.dispose();
  }

  void _play(int index, {double position = 0}) {
    if (_busy || _leaving) return;
    setState(() {
      _busy = true;
      _started = false;
      _played = false;
      _error = null;
      _index = index;
      _position = position;
      _duration = 0;
      _state = 'loading';
      _intent = true;
    });
    _syncMedia();
    _pending = () async {
      try {
        await _session.repository.castPlay(
          widget.device,
          _session.detail.drama,
          _episodes[index],
          quality: _session.quality,
          position: position,
        );
        _started = true;
      } catch (error) {
        _error = '$error';
      }
      _busy = false;
      if (mounted) {
        setState(() {});
        _syncMedia();
      }
    }();
  }

  void _syncMedia() {
    final episode = _episodes[_index];
    MediaControls.instance.update(
      this,
      MediaState(
        title: _session.detail.drama.title,
        subtitle: '${episode.title} · ${widget.device.name}',
        artwork: _session.repository.knownCover(_session.detail.drama) ?? '',
        active: _intent && !_leaving && (_busy || _started),
        playing: !_busy && _state == 'playing',
        position: Duration(milliseconds: (_position * 1000).round()),
        duration: Duration(milliseconds: (_duration * 1000).round()),
        rate: 1,
        hasPrevious: _index > 0,
        hasNext: _index + 1 < _episodes.length,
        remote: true,
      ),
      _mediaCommand,
    );
  }

  void _mediaCommand(MediaCommand command, Duration? position) {
    if (!mounted || !_started || _busy || _leaving) return;
    switch (command) {
      case MediaCommand.play:
        _setPlaying(true);
      case MediaCommand.pause:
        _setPlaying(false);
      case MediaCommand.toggle:
        _setPlaying(_state != 'playing');
      case MediaCommand.next:
        if (_index + 1 < _episodes.length) _play(_index + 1);
      case MediaCommand.previous:
        if (_index > 0) _play(_index - 1);
      case MediaCommand.seek:
        if (position == null || _duration <= 0) return;
        setState(() => _position = position.inMilliseconds / 1000);
        unawaited(_control('seek', position: _position));
    }
  }

  void _setPlaying(bool playing) {
    _intent = playing;
    _syncMedia();
    unawaited(_control(playing ? 'resume' : 'pause'));
  }

  Future<void> _poll() async {
    if (!_started || _busy || _polling || _leaving) return;
    _polling = true;
    try {
      final status = await _session.repository.castStatus();
      if (!mounted || _busy || _leaving) return;
      _failures = 0;
      var ended = false;
      if (status.state == 'playing' || status.state == 'paused') {
        _played = true;
        if (status.state == 'playing' && _state != 'playing') _intent = true;
        _position = status.position;
        if (status.duration > 0) _duration = status.duration;
        if (++_ticks % 5 == 0) _save();
      } else if (status.state == 'stopped' && _played) {
        _played = false;
        ended = _duration > 0 && _position >= _duration - 5;
        if (ended) _position = _duration;
        _save();
      }
      setState(() {
        _state = status.state;
        _error = null;
      });
      if (ended && _index + 1 < _episodes.length) {
        _play(_index + 1);
      } else {
        if (ended) _intent = false;
        _syncMedia();
      }
    } catch (error) {
      if (mounted && !_busy && ++_failures >= 3) {
        setState(() => _error = '$error');
      }
    } finally {
      _polling = false;
    }
  }

  void _save() {
    if (_position < .1) return;
    unawaited(
      _session.store
          .saveWatch(
            WatchEntry(
              drama: _session.repository.catalogUpdates.current(
                _session.detail.drama,
              ),
              episode: _episodes[_index].number,
              position: _position,
              duration: _duration,
              updatedAt: DateTime.now(),
            ),
            quiet: true,
          )
          .catchError((Object _) {}),
    );
  }

  Future<void> _control(String command, {double position = 0}) async {
    try {
      await _session.repository.castControl(command, position: position);
    } catch (error) {
      if (mounted) setState(() => _error = '$error');
    }
  }

  Future<void> _exit() async {
    if (_leaving) return;
    setState(() => _leaving = true);
    _timer?.cancel();
    _save();
    final navigator = Navigator.of(context);
    await _pending;
    try {
      await _session.repository.castControl('stop');
    } catch (_) {}
    if (mounted) navigator.pop((_index, _position));
  }

  String get _label {
    if (_leaving) return tr('正在结束投屏…');
    if (_busy) return tr('正在连接「{0}」…', [widget.device.name]);
    if (!_started) return tr('投屏没有成功');
    return switch (_state) {
      'playing' => tr('正在播放'),
      'paused' => tr('已暂停'),
      'loading' => tr('电视正在加载…'),
      _ => tr('已停止'),
    };
  }

  @override
  Widget build(BuildContext context) => Theme(
    data: playerTheme(context),
    child: Builder(
      builder: (context) {
        final colors = Theme.of(context).colorScheme;
        final active = _started && !_busy && !_leaving;
        final seekable = active && _duration > 0;
        final max = _duration > 0 ? _duration : 1.0;
        final shown = (_drag ?? _position).clamp(0.0, max);
        final muted = TextStyle(fontSize: 13, color: colors.onSurfaceVariant);
        return PopScope(
          canPop: false,
          onPopInvokedWithResult: (didPop, _) {
            if (!didPop) unawaited(_exit());
          },
          child: Scaffold(
            appBar: AppBar(
              leading: BackButton(onPressed: _exit),
              title: Text(tr('投屏')),
            ),
            body: SafeArea(
              child: Center(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.all(24),
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 480),
                    child: Column(
                      spacing: 12,
                      children: [
                        Icon(
                          Icons.cast_connected_rounded,
                          size: 56,
                          color: colors.primary,
                        ),
                        Text(
                          widget.device.name,
                          textAlign: TextAlign.center,
                          style: const TextStyle(
                            fontSize: 20,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        Text(
                          '${_session.detail.drama.title} · ${_episodes[_index].title}',
                          textAlign: TextAlign.center,
                        ),
                        Text(_label, style: muted),
                        if (_error case final error?)
                          Text(
                            error,
                            textAlign: TextAlign.center,
                            style: TextStyle(color: colors.error),
                          ),
                        Slider(
                          value: shown,
                          max: max,
                          onChanged: seekable
                              ? (value) => setState(() => _drag = value)
                              : null,
                          onChangeEnd: (value) {
                            setState(() {
                              _drag = null;
                              _position = value;
                            });
                            unawaited(_control('seek', position: value));
                          },
                        ),
                        Text(
                          '${formatClock(Duration(milliseconds: (shown * 1000).round()))} / ${formatClock(Duration(milliseconds: (_duration * 1000).round()))}',
                          style: muted.copyWith(
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                        Row(
                          mainAxisAlignment: MainAxisAlignment.center,
                          spacing: 16,
                          children: [
                            IconButton(
                              onPressed: !_busy && !_leaving && _index > 0
                                  ? () => _play(_index - 1)
                                  : null,
                              icon: const Icon(Icons.skip_previous_rounded),
                              iconSize: 32,
                              tooltip: tr('上一集'),
                            ),
                            if (_started || _busy)
                              IconButton.filled(
                                onPressed: active
                                    ? () => _setPlaying(_state != 'playing')
                                    : null,
                                icon: Icon(
                                  _state == 'playing'
                                      ? Icons.pause_rounded
                                      : Icons.play_arrow_rounded,
                                ),
                                iconSize: 40,
                                tooltip: _state == 'playing'
                                    ? tr('暂停')
                                    : tr('播放'),
                              )
                            else
                              IconButton.filled(
                                onPressed: _leaving
                                    ? null
                                    : () => _play(_index, position: _position),
                                icon: const Icon(Icons.refresh_rounded),
                                iconSize: 40,
                                tooltip: tr('重试'),
                              ),
                            IconButton(
                              onPressed:
                                  !_busy &&
                                      !_leaving &&
                                      _index + 1 < _episodes.length
                                  ? () => _play(_index + 1)
                                  : null,
                              icon: const Icon(Icons.skip_next_rounded),
                              iconSize: 32,
                              tooltip: tr('下一集'),
                            ),
                          ],
                        ),
                        FilledButton.tonal(
                          onPressed: _leaving ? null : _exit,
                          child: Text(tr('结束投屏')),
                        ),
                        Text(
                          Platform.isAndroid
                              ? tr(
                                  '投屏期间可以切到后台或熄屏，但不要从最近任务里划掉应用：视频要经本机转给电视，自动下一集和观看进度也靠应用运行。',
                                )
                              : tr('投屏期间请保持应用运行：视频要经本机转给电视，自动下一集和观看进度也靠应用运行。'),
                          textAlign: TextAlign.center,
                          style: muted,
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
      },
    ),
  );
}

/// iOS 系统隔空播放控制页。系统播放器由原生全屏呈现（右上角隔空播放按钮选设备），
/// 这个页面负责拿播放状态、保存观看进度，并在用户结束时释放 Go 层流会话。
class AirPlayPage extends StatefulWidget {
  const AirPlayPage({
    super.key,
    required this.session,
    required this.url,
    required this.title,
  });
  final PlaybackSession session;
  final String url;
  final String title;

  @override
  State<AirPlayPage> createState() => _AirPlayPageState();
}

class _AirPlayPageState extends State<AirPlayPage> {
  Timer? _timer;
  StreamSubscription<String>? _events;
  String _state = 'loading';
  double _position = 0;
  double _duration = 0;
  bool _closing = false;

  PlaybackSession get _session => widget.session;

  @override
  void initState() {
    super.initState();
    _events = AirPlay.instance.events.listen((event) {
      if (event == 'dismissed') {
        _finish();
      } else if (event == 'ended') {
        _save();
      }
    });
    _start();
    _timer = Timer.periodic(const Duration(seconds: 1), (_) => _poll());
  }

  Future<void> _start() async {
    await AirPlay.instance.play(
      url: widget.url,
      title: widget.title,
      position: _session.currentPosition,
    );
  }

  Future<void> _poll() async {
    if (_closing) return;
    try {
      final status = await AirPlay.instance.status();
      if (!mounted || _closing) return;
      setState(() {
        _state = status.state;
        _position = status.position / 1000;
        _duration = status.duration / 1000;
      });
      if (_position > .1) _save();
    } catch (_) {}
  }

  void _save() {
    if (_position < .1) return;
    unawaited(
      _session.store
          .saveWatch(
            WatchEntry(
              drama: _session.repository.catalogUpdates.current(
                _session.detail.drama,
              ),
              episode: _session.detail.episodes[_session.index].number,
              position: _position,
              duration: _duration,
              updatedAt: DateTime.now(),
            ),
            quiet: true,
          )
          .catchError((Object _) {}),
    );
  }

  Future<void> _finish({bool release = true}) async {
    if (_closing) return;
    _closing = true;
    _timer?.cancel();
    await _events?.cancel();
    _save();
    if (release) {
      await AirPlay.instance.stop();
      unawaited(_session.repository.airplayStop().catchError((Object _) {}));
    }
    if (mounted && Navigator.of(context).canPop()) {
      Navigator.of(context).pop(_position);
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    _events?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Theme(
    data: playerTheme(context),
    child: Scaffold(
      appBar: AppBar(
        leading: BackButton(onPressed: () => unawaited(_finish())),
        title: Text(tr('系统隔空播放')),
      ),
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 480),
              child: Column(
                spacing: 16,
                children: [
                  const Icon(Icons.cast_rounded, size: 64),
                  Text(
                    widget.title,
                    textAlign: TextAlign.center,
                    style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w700),
                  ),
                  Text(
                    AirPlay.label(_state),
                    textAlign: TextAlign.center,
                  ),
                  if (_duration > 0)
                    LinearProgressIndicator(
                      value: (_position / _duration).clamp(0.0, 1.0),
                    ),
                  Text(
                    '${formatClock(Duration(milliseconds: (_position * 1000).round()))} / ${formatClock(Duration(milliseconds: (_duration * 1000).round()))}',
                  ),
                  const SizedBox(height: 8),
                  Text(
                    tr('点按系统播放器右上角的隔空播放按钮，选择 Apple TV 或支持 AirPlay 的电视即可投屏。投屏期间请保持本 App 在前台。'),
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 13,
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                    ),
                  ),
                  FilledButton.tonal(
                    onPressed: () => unawaited(_finish()),
                    child: Text(tr('结束投屏')),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    ),
  );
}
