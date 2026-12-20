import 'dart:async';
import 'dart:ui';

import 'package:duanju_app/core_bridge.dart';
import 'package:duanju_app/local_store.dart';
import 'package:duanju_app/models.dart';
import 'package:duanju_app/playback_session.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart';

import 'support/fake_player.dart';
import 'support/fakes.dart';

class _PlaybackRepository extends FakeRepository {
  final resolved = <({int episode, int quality})>[];
  final released = <String>[];
  final preloaded = <int>[];
  var fallbacks = 0;
  var resolveFailure = '';
  var cancelPreloads = 0;
  Completer<PlaybackPlan?>? preloadGate;
  Completer<PlaybackPlan>? resolveGate;
  var _sessions = 0;

  PlaybackPlan _plan({int route = 0}) {
    _sessions++;
    return PlaybackPlan(
      url: 'https://media.test/$_sessions.m3u8',
      decryptedUrl: 'https://media.test/$_sessions.m3u8?decrypt=1',
      session: 'session-$_sessions',
      routeIndex: route,
      routeCount: 2,
      quality: 1080,
      qualities: const [1080, 720],
    );
  }

  @override
  Future<PlaybackPlan> resolve(
    Drama drama,
    Episode episode, {
    int quality = 0,
  }) async {
    resolved.add((episode: episode.number, quality: quality));
    if (resolveFailure.isNotEmpty) throw AppFailure(resolveFailure);
    final gate = resolveGate;
    if (gate != null) {
      resolveGate = null;
      return gate.future;
    }
    return _plan();
  }

  @override
  Future<PlaybackPlan> fallback(PlaybackPlan current) async {
    fallbacks++;
    return _plan(route: current.routeIndex + 1);
  }

  @override
  Future<PlaybackPlan?> preload(
    Drama drama,
    Episode episode, {
    int quality = 0,
    bool online = false,
  }) async {
    preloaded.add(episode.number);
    final gate = preloadGate;
    if (gate != null) return gate.future;
    return _plan();
  }

  @override
  Future<void> cancelPreload() async {
    cancelPreloads++;
  }

  @override
  Future<void> release(String session) async => released.add(session);
}

final _show = drama('show', title: '测试剧');

Future<(PlaybackSession, FakePlayer)> _open(
  _PlaybackRepository repository,
  LocalStore store, {
  int index = 0,
  double position = 0,
  FakePlayer? standby,
  bool autoplay = true,
  bool feedMode = false,
  bool recordHistory = true,
  int episodeCount = 3,
  DramaDetail? detailOverride,
  PlaybackPlan? seedPlan,
}) async {
  final player = FakePlayer();
  final session = PlaybackSession(
    repository: repository,
    store: store,
    detail: detailOverride ?? dramaDetail(_show, count: episodeCount),
    player: player,
    standby: standby,
    index: index,
    position: position,
    autoplay: autoplay,
    feedMode: feedMode,
    recordHistory: recordHistory,
    seedPlan: seedPlan,
  );
  addTearDown(() {
    if (_closed.add(session)) session.dispose();
  });
  await pumpEventQueue();
  return (session, player);
}

final _closed = <PlaybackSession>{};

void _close(PlaybackSession session) {
  _closed.add(session);
  session.dispose();
}

Duration _seconds(num value) => Duration(milliseconds: (value * 1000).round());

Future<void> _settle(FakePlayer player) async {
  player.state = player.state.copyWith(buffer: _seconds(80));
  player.progress(_seconds(60), duration: _seconds(100));
  await Future<void>.delayed(const Duration(milliseconds: 700));
  await pumpEventQueue();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('blocked words saved elsewhere reach the playing session', () async {
    final store = await openStore();
    final (session, _) = await _open(_PlaybackRepository(), store);

    await store.setPlaybackPreferences(
      store.playbackPreferences.copyWith(danmakuWords: const ['剧透']),
    );
    expect(session.danmaku.blockedWords, ['剧透']);
  });

  test('opens the episode at the resume position and saves progress', () async {
    final repository = _PlaybackRepository();
    final store = await openStore();
    final (session, player) = await _open(
      repository,
      store,
      index: 1,
      position: 30,
    );

    expect(session.ready, isTrue);
    expect(session.episode.number, 2);
    expect(repository.resolved.single, (episode: 2, quality: 0));
    expect(player.opened.single.uri, 'https://media.test/1.m3u8');
    expect(player.opened.single.start, _seconds(30));
    expect(player.rates, [1.0]);
    expect(session.qualityLabel, '自动（1080P）');

    player.progress(_seconds(40), duration: _seconds(100));
    await session.saveProgress();
    final watch = store.watched(_show.id)!;
    expect(watch.episode, 2);
    expect(watch.position, 40);
    expect(watch.duration, 100);
  });

  test('a finished episode moves on to the next one', () async {
    final repository = _PlaybackRepository();
    final store = await openStore();
    final (session, player) = await _open(repository, store);

    player.progress(_seconds(99.5), duration: _seconds(100));
    player.finish();
    await pumpEventQueue();

    expect(session.index, 1);
    expect(session.ready, isTrue);
    expect(player.opened, hasLength(2));
    expect(player.opened.last.start, isNull);
    expect(repository.released, contains('session-1'));
    expect(store.watched(_show.id)!.episode, 1);
  });

  test('the last episode stops at its end instead of looping', () async {
    final repository = _PlaybackRepository();
    final store = await openStore();
    final (session, player) = await _open(repository, store, index: 2);

    player.progress(_seconds(99.5), duration: _seconds(100));
    player.finish();
    await pumpEventQueue();

    expect(session.index, 2);
    expect(player.opened, hasLength(1));
    expect(store.watched(_show.id)!.episode, 3);
  });

  test(
    'normal player: next() on the last season jumps to the next season first episode',
    () async {
      final repository = _PlaybackRepository();
      final store = await openStore();
      final season2 = drama('show-s2', title: '测试剧第二季');
      final base = dramaDetail(_show, count: 3);
      final detailWithSeasons = DramaDetail(
        _show,
        base.episodes,
        seasons: [
          DramaSeason(number: 1, drama: _show),
          DramaSeason(number: 2, drama: season2),
        ],
      );
      repository.details[season2.id] = dramaDetail(season2, count: 3);
      final (session, _) = await _open(
        repository,
        store,
        detailOverride: detailWithSeasons,
        index: 2, // 本季最后一集
      );

      expect(session.hasNext, isFalse);
      expect(session.hasNextOrSeason, isTrue);
      final moved = await session.next();
      for (var i = 0; i < 10; i++) {
        await pumpEventQueue();
      }

      expect(moved, isTrue);
      expect(session.detail.drama.id, season2.id);
      expect(session.index, 0); // 下一季第一集
    },
  );

  test(
    'normal player: finishing the last season auto-advances to the next season first episode',
    () async {
      final repository = _PlaybackRepository();
      final store = await openStore();
      final season2 = drama('show-s2', title: '测试剧第二季');
      final base = dramaDetail(_show, count: 3);
      final detailWithSeasons = DramaDetail(
        _show,
        base.episodes,
        seasons: [
          DramaSeason(number: 1, drama: _show),
          DramaSeason(number: 2, drama: season2),
        ],
      );
      repository.details[season2.id] = dramaDetail(season2, count: 3);
      final (session, player) = await _open(
        repository,
        store,
        detailOverride: detailWithSeasons,
        index: 2, // 本季最后一集
      );

      player.progress(_seconds(99.5), duration: _seconds(100));
      player.finish();
      for (var i = 0; i < 10; i++) {
        await pumpEventQueue();
      }

      expect(session.detail.drama.id, season2.id);
      expect(session.index, 0); // 下一季第一集
    },
  );

  test('a player error switches to the other route at the same spot', () async {
    final repository = _PlaybackRepository();
    final store = await openStore();
    final (session, player) = await _open(repository, store);

    player.progress(_seconds(20), duration: _seconds(100));
    player.fail('connection reset by https://media.test/1.m3u8?token=x');
    await Future<void>.delayed(const Duration(milliseconds: 1000));
    await pumpEventQueue();

    expect(repository.fallbacks, 1);
    expect(repository.resolved, hasLength(1));
    expect(player.opened, hasLength(2));
    expect(player.opened.last.start, _seconds(20));
    expect(session.ready, isTrue);
    expect(repository.released, contains('session-1'));
  });

  test('a quality change is saved and reloads where it was', () async {
    final repository = _PlaybackRepository();
    final store = await openStore();
    final (session, player) = await _open(repository, store);

    player.progress(_seconds(15), duration: _seconds(100));
    await session.setQuality(720);

    expect(store.playbackPreferences.quality, 720);
    expect(repository.resolved.last, (episode: 1, quality: 720));
    expect(player.opened.last.start, _seconds(15));
    expect(session.qualityLabel, '720P');
  });

  test('speed changes are saved and applied unless boosting', () async {
    final repository = _PlaybackRepository();
    final store = await openStore();
    final (session, player) = await _open(repository, store);

    await session.setSpeed(1.5);
    expect(store.playbackPreferences.speed, 1.5);
    expect(player.rates.last, 1.5);

    session.beginBoost();
    await Future<void>.delayed(const Duration(milliseconds: 400));
    expect(session.boosting, isTrue);
    expect(player.rates.last, 2);
    expect(session.endBoost(), isTrue);
    await pumpEventQueue();
    expect(player.rates.last, 1.5);
    expect(session.endBoost(), isFalse);
  });

  test('a volume change while paused flushes audio before resuming', () async {
    final repository = _PlaybackRepository();
    final store = await openStore();
    final (session, player) = await _open(repository, store);

    player.progress(_seconds(12), duration: _seconds(100));
    session.togglePlayback();
    await pumpEventQueue();
    expect(player.state.playing, isFalse);

    expect(session.toggleMute(), 0);
    session.togglePlayback();
    await pumpEventQueue();
    expect(player.seeks, [_seconds(12)]);
    expect(player.state.playing, isTrue);

    session.togglePlayback();
    session.togglePlayback();
    await pumpEventQueue();
    expect(player.seeks, hasLength(1));
  });

  test('a failed resolve shows the reason and retry loads again', () async {
    final repository = _PlaybackRepository()..resolveFailure = '站源暂时不可用';
    final store = await openStore();
    final (session, player) = await _open(repository, store);

    expect(session.ready, isFalse);
    expect(session.error, '站源暂时不可用');
    expect(player.opened, isEmpty);

    repository.resolveFailure = '';
    await session.retry();
    expect(session.error, isNull);
    expect(session.ready, isTrue);
    expect(player.opened, hasLength(1));
  });

  test('restarting after a failure opens the same episode from zero', () async {
    final repository = _PlaybackRepository()..resolveFailure = '播放地址暂不可用';
    final store = await openStore();
    final (session, player) = await _open(
      repository,
      store,
      index: 1,
      position: 35,
    );
    expect(session.currentPosition, 35);
    expect(session.error, isNotNull);

    repository.resolveFailure = '';
    await session.retryFromStart();
    expect(repository.resolved.last.episode, 2);
    expect(player.opened.single.start, isNull);
    expect(session.currentPosition, 0);
  });

  test('switching users pauses and stops recording progress', () async {
    final repository = _PlaybackRepository();
    final store = await openStore(viewerPreferences);
    final (session, player) = await _open(repository, store);

    player.progress(_seconds(30), duration: _seconds(100));
    await store.switchProfile('viewer');
    await pumpEventQueue();

    expect(player.state.playing, isFalse);
    await session.saveProgress();
    expect(store.watched(_show.id), isNull);
    expect(() => session.setSpeed(2), throwsStateError);
  });

  test('closing saves progress and releases the session and player', () async {
    final repository = _PlaybackRepository();
    final store = await openStore();
    final (session, player) = await _open(repository, store);

    player.progress(_seconds(50), duration: _seconds(100));
    _close(session);
    await pumpEventQueue();

    expect(store.watched(_show.id)!.position, 50);
    expect(repository.released, contains('session-1'));
    expect(player.disposed, isTrue);
  });

  test('video size sets the aspect ratio', () async {
    final repository = _PlaybackRepository();
    final store = await openStore();
    final (session, player) = await _open(repository, store);

    player.resize(1920, 1080);
    expect(session.aspectRatio, closeTo(16 / 9, .001));
    expect(
      videoDisplaySize(const VideoParams(w: 1920, h: 1080, rotate: 90)),
      const Size(1080, 1920),
    );
  });

  test('a paused preopen records nothing until it starts', () async {
    final repository = _PlaybackRepository();
    final store = await openStore();
    final (session, player) = await _open(
      repository,
      store,
      position: 30,
      autoplay: false,
    );

    expect(player.opened.single.start, _seconds(30));
    expect(player.state.playing, isFalse);
    player.progress(_seconds(31), duration: _seconds(100));
    await session.saveProgress();
    expect(store.watched(_show.id), isNull);

    session.start(0, position: 30);
    await pumpEventQueue();
    expect(player.state.playing, isTrue);
    expect(player.opened, hasLength(1));
    await session.saveProgress();
    expect(store.watched(_show.id)!.position, 31);
  });

  test(
    'starting a different episode than the preopened one loads it',
    () async {
      final repository = _PlaybackRepository();
      final store = await openStore();
      final (session, player) = await _open(
        repository,
        store,
        position: 30,
        autoplay: false,
      );

      session.start(2);
      await pumpEventQueue();

      expect(session.index, 2);
      expect(repository.resolved.last.episode, 3);
      expect(player.opened.last.start, isNull);
      expect(player.state.playing, isTrue);
    },
  );

  test('the next episode waits paused in the standby player', () async {
    final repository = _PlaybackRepository();
    final store = await openStore();
    final standby = FakePlayer();
    final (session, player) = await _open(repository, store, standby: standby);

    await _settle(player);

    expect(repository.preloaded, [2]);
    expect(session.standbyIndex, 1);
    expect(identical(session.standby, standby), isTrue);
    expect(standby.opened.single.uri, 'https://media.test/2.m3u8');
    expect(standby.state.playing, isFalse);

    player.finish();
    await pumpEventQueue();

    expect(session.index, 1);
    expect(identical(session.player, standby), isTrue);
    expect(standby.state.playing, isTrue);
    expect(standby.opened, hasLength(1));
    expect(repository.resolved, hasLength(1));
    expect(player.stops, greaterThan(0));
    expect(repository.released, contains('session-1'));
    expect(session.standbyIndex, -1);
  });

  test('jumping elsewhere drops the waiting next episode', () async {
    final repository = _PlaybackRepository();
    final store = await openStore();
    final standby = FakePlayer();
    final (session, player) = await _open(repository, store, standby: standby);
    await _settle(player);

    await session.play(2);

    expect(identical(session.player, player), isTrue);
    expect(session.standbyIndex, -1);
    expect(standby.stops, greaterThan(0));
    expect(repository.released, contains('session-2'));
    expect(repository.resolved.last.episode, 3);
  });

  test('a locked boost survives pausing and switching episodes', () async {
    final repository = _PlaybackRepository();
    final store = await openStore();
    final (session, player) = await _open(repository, store);

    session.setBoostLocked(true);
    await pumpEventQueue();
    expect(player.rates.last, 2);

    session.togglePlayback();
    await pumpEventQueue();
    expect(session.boosting, isTrue);

    await session.play(1);
    expect(player.rates.last, 2);
    expect(session.boostLocked, isTrue);

    session.setBoostLocked(false);
    await pumpEventQueue();
    expect(player.rates.last, 1);
    expect(session.boosting, isFalse);
  });

  test('holding boosts at once and letting go restores the speed', () async {
    final repository = _PlaybackRepository();
    final store = await openStore();
    final (session, player) = await _open(repository, store);

    session.holdBoost();
    await pumpEventQueue();
    expect(player.rates.last, 2);

    session.endBoost();
    await pumpEventQueue();
    expect(player.rates.last, 1);

    await store.setPlaybackPreferences(
      store.playbackPreferences.copyWith(boostSpeed: 3),
    );
    session.holdBoost();
    await pumpEventQueue();
    expect(player.rates.last, 3);
  });

  test(
    'a long episode still opens near the end and keeps loading while paused',
    () async {
      final repository = _PlaybackRepository();
      final store = await openStore();
      final standby = FakePlayer();
      final (session, player) = await _open(
        repository,
        store,
        standby: standby,
      );

      session.togglePlayback();
      player.state = player.state.copyWith(buffer: _seconds(24));
      player.progress(_seconds(20), duration: _seconds(3600));
      await Future<void>.delayed(const Duration(milliseconds: 700));
      await pumpEventQueue();
      expect(repository.preloaded, isEmpty);
      expect(session.standbyIndex, -1);

      player.state = player.state.copyWith(buffer: _seconds(3590));
      player.progress(_seconds(3560), duration: _seconds(3600));
      await Future<void>.delayed(const Duration(milliseconds: 700));
      await pumpEventQueue();

      expect(player.state.playing, isFalse);
      expect(session.standbyIndex, 1);
    },
  );

  test('short episodes preload the next one early', () async {
    final repository = _PlaybackRepository();
    final store = await openStore();
    final standby = FakePlayer();
    final (session, player) = await _open(repository, store, standby: standby);

    // 2 分钟短剧：刚播 3 秒就应开始准备下一集，而不是等到过半/只剩 45 秒。
    player.state = player.state.copyWith(buffer: _seconds(20));
    player.progress(_seconds(3), duration: _seconds(120));
    await Future<void>.delayed(const Duration(milliseconds: 700));
    await pumpEventQueue();

    expect(repository.preloaded, [2]);
    expect(session.standbyIndex, 1);
  });

  test(
    'switching while the next episode is still preloading reuses it',
    () async {
      final repository = _PlaybackRepository()
        ..preloadGate = Completer<PlaybackPlan?>();
      final store = await openStore();
      final standby = FakePlayer();
      final (session, player) = await _open(
        repository,
        store,
        standby: standby,
      );

      player.state = player.state.copyWith(buffer: _seconds(20));
      player.progress(_seconds(3), duration: _seconds(120));
      await Future<void>.delayed(const Duration(milliseconds: 700));
      await pumpEventQueue();
      expect(repository.preloaded, [2]);
      expect(session.standbyIndex, -1);

      final switching = session.play(1);
      await pumpEventQueue();
      // 仍在等下一集的预加载结果，不应取消它重新解析。
      expect(repository.resolved, hasLength(1));
      expect(session.ready, isFalse);

      repository.preloadGate!.complete(
        const PlaybackPlan(
          url: 'https://media.test/preloaded.m3u8',
          session: 'preloaded-session',
        ),
      );
      await switching;
      await pumpEventQueue();

      expect(repository.resolved, hasLength(1));
      expect(repository.preloaded, [2]);
      expect(session.index, 1);
      expect(session.ready, isTrue);
      expect(player.opened.last.uri, 'https://media.test/preloaded.m3u8');
      expect(repository.released, isNot(contains('preloaded-session')));
    },
  );

  test('buffering does not cancel a running preload', () async {
    final repository = _PlaybackRepository()
      ..preloadGate = Completer<PlaybackPlan?>();
    final store = await openStore();
    final (session, player) = await _open(repository, store);

    player.state = player.state.copyWith(buffer: _seconds(20));
    player.progress(_seconds(3), duration: _seconds(120));
    await Future<void>.delayed(const Duration(milliseconds: 700));
    await pumpEventQueue();
    expect(repository.preloaded, [2]);

    player.buffer(true);
    await pumpEventQueue();
    expect(repository.cancelPreloads, 0);

    repository.preloadGate!.complete(
      const PlaybackPlan(
        url: 'https://media.test/preloaded.m3u8',
        session: 'preloaded-session',
      ),
    );
    await pumpEventQueue();
    player.buffer(false);
    await pumpEventQueue();

    player.progress(_seconds(119.5), duration: _seconds(120));
    player.finish();
    await pumpEventQueue();

    expect(repository.resolved, hasLength(1));
    expect(session.index, 1);
    expect(player.opened.last.uri, 'https://media.test/preloaded.m3u8');
  });

  test(
    'feed mode delays the next episode until playback passes halfway',
    () async {
      final repository = _PlaybackRepository();
      final store = await openStore();
      final standby = FakePlayer();
      final (session, player) = await _open(
        repository,
        store,
        standby: standby,
        feedMode: true,
      );

      // 进度未过半（20/100）：即使缓冲充足也不预开本剧下一集。
      player.state = player.state.copyWith(buffer: _seconds(90));
      player.progress(_seconds(20), duration: _seconds(100));
      await Future<void>.delayed(const Duration(milliseconds: 700));
      await pumpEventQueue();
      expect(repository.preloaded, isEmpty);
      expect(session.standbyIndex, -1);

      // 过半（60/100）后才追加本剧下一集的预开。
      player.progress(_seconds(60), duration: _seconds(100));
      await Future<void>.delayed(const Duration(milliseconds: 700));
      await pumpEventQueue();
      expect(repository.preloaded, contains(2));
      expect(session.standbyIndex, 1);
    },
  );

  test(
    'feed mode: finishing a middle episode enters fullscreen and plays the next one',
    () async {
      final repository = _PlaybackRepository();
      final store = await openStore();
      final (session, player) = await _open(repository, store, feedMode: true);
      var fullscreenCalls = 0;
      var advanceCalls = 0;
      session.onFeedEpisodeComplete = () => fullscreenCalls++;
      session.onFeedSingleEpisodeComplete = () => advanceCalls++;

      // 第 1 集（共 3 集）播完：还有下一集 → 进全屏 + 播第 2 集。
      player.progress(_seconds(99.5), duration: _seconds(100));
      player.finish();
      await pumpEventQueue();

      expect(fullscreenCalls, 1);
      expect(advanceCalls, 0);
      expect(session.index, 1);
    },
  );

  test(
    'feed mode: finishing the last episode enters fullscreen and loops to the first',
    () async {
      final repository = _PlaybackRepository();
      final store = await openStore();
      final (session, player) = await _open(
        repository,
        store,
        index: 2, // 共 3 集，最后一集
        feedMode: true,
      );
      var fullscreenCalls = 0;
      var advanceCalls = 0;
      session.onFeedEpisodeComplete = () => fullscreenCalls++;
      session.onFeedSingleEpisodeComplete = () => advanceCalls++;

      player.progress(_seconds(99.5), duration: _seconds(100));
      player.finish();
      await pumpEventQueue();

      expect(fullscreenCalls, 1);
      expect(advanceCalls, 0);
      expect(session.index, 0); // 回到本剧第一集
    },
  );

  test(
    'feed mode: finishing the last episode with a next season enters fullscreen and plays its first episode',
    () async {
      final repository = _PlaybackRepository();
      final store = await openStore();
      final season2 = drama('show-s2', title: '测试剧第二季');
      final base = dramaDetail(_show, count: 3);
      final detailWithSeasons = DramaDetail(
        _show,
        base.episodes,
        seasons: [
          DramaSeason(number: 1, drama: _show),
          DramaSeason(number: 2, drama: season2),
        ],
      );
      // 下一季要有可播剧集，_switchSeason 才能成功切过去。
      repository.details[season2.id] = dramaDetail(season2, count: 3);
      final (session, player) = await _open(
        repository,
        store,
        detailOverride: detailWithSeasons,
        index: 2, // 本季共 3 集，最后一集
        feedMode: true,
      );
      var fullscreenCalls = 0;
      var advanceCalls = 0;
      session.onFeedEpisodeComplete = () => fullscreenCalls++;
      session.onFeedSingleEpisodeComplete = () => advanceCalls++;

      player.progress(_seconds(99.5), duration: _seconds(100));
      player.finish();
      // 切季跨多次 await（saveProgress/detail/play），多泵几轮确保落定。
      for (var i = 0; i < 10; i++) {
        await pumpEventQueue();
      }

      expect(fullscreenCalls, 1);
      expect(advanceCalls, 0);
      expect(session.detail.drama.id, season2.id); // 切到下一季
      expect(session.index, 0); // 下一季第一集
    },
  );

  test(
    'feed mode: a single-episode drama advances without entering fullscreen',
    () async {
      final repository = _PlaybackRepository();
      final store = await openStore();
      final (session, player) = await _open(
        repository,
        store,
        episodeCount: 1,
        feedMode: true,
      );
      var fullscreenCalls = 0;
      var advanceCalls = 0;
      session.onFeedEpisodeComplete = () => fullscreenCalls++;
      session.onFeedSingleEpisodeComplete = () => advanceCalls++;

      player.progress(_seconds(99.5), duration: _seconds(100));
      player.finish();
      await pumpEventQueue();

      expect(advanceCalls, 1); // 换下一部剧
      expect(fullscreenCalls, 0); // 不进全屏
      expect(session.index, 0);
      expect(player.opened, hasLength(1)); // 本剧不切集
    },
  );

  test(
    'feed mode: a single-episode drama stops at sleep-at-episode-end instead of advancing',
    () async {
      final repository = _PlaybackRepository();
      final store = await openStore();
      final (session, player) = await _open(
        repository,
        store,
        episodeCount: 1,
        feedMode: true,
      );
      var fullscreenCalls = 0;
      var advanceCalls = 0;
      session.onFeedEpisodeComplete = () => fullscreenCalls++;
      session.onFeedSingleEpisodeComplete = () => advanceCalls++;
      session.setSleepTimer(episodeEnd: true);
      await pumpEventQueue();

      player.progress(_seconds(99.5), duration: _seconds(100));
      player.finish();
      await pumpEventQueue();

      expect(advanceCalls, 0); // 睡眠定时到点：不换下一部剧
      expect(fullscreenCalls, 0); // 不进全屏
      expect(session.paused, isTrue); // 停播
      expect(session.sleepAtEpisodeEnd, isFalse); // 睡眠标志已清除
      expect(player.opened, hasLength(1));
    },
  );

  test(
    'fullscreen switches preload back to the current drama, feed mode keeps the next-drama cache',
    () async {
      final repository = _PlaybackRepository();
      final store = await openStore();
      final standby = FakePlayer();
      final (session, player) = await _open(
        repository,
        store,
        standby: standby,
        feedMode: true,
      );

      // 刷剧态：进度未过半（39/80），即使接近结尾（剩 41s）也被过半门槛挡住。
      player.state = player.state.copyWith(buffer: _seconds(75));
      player.progress(_seconds(39), duration: _seconds(80));
      await Future<void>.delayed(const Duration(milliseconds: 700));
      await pumpEventQueue();
      expect(repository.preloaded, isEmpty);

      // 进入全屏：切回常规点播策略，接近结尾（剩 41s≤45s）即预开本剧下一集。
      session.setFeedMode(false);
      await Future<void>.delayed(const Duration(milliseconds: 700));
      await pumpEventQueue();
      expect(repository.preloaded, contains(2));
      expect(session.standbyIndex, 1);

      // 退出全屏：恢复刷剧态门槛，后续集数不再因刷剧态提前追加。
      repository.preloaded.clear();
      session.setFeedMode(true);
      expect(session.feedMode, isTrue);
    },
  );

  test('feed mode consumes a seeded plan without resolving again', () async {
    final repository = _PlaybackRepository();
    final store = await openStore();
    final seed = PlaybackPlan(
      url: 'https://media.test/seeded.m3u8',
      session: 'seeded-session',
      quality: 1080,
    );
    final (session, player) = await _open(
      repository,
      store,
      seedPlan: seed,
      feedMode: true,
    );

    expect(session.ready, isTrue);
    expect(player.opened.single.uri, 'https://media.test/seeded.m3u8');
    // 首播直接命中预热计划，不应再触发一次 resolve。
    expect(repository.resolved, isEmpty);
    expect(repository.released, isNot(contains('seeded-session')));
  });

  test('feed browsing records no history until fullscreen begins', () async {
    final repository = _PlaybackRepository();
    final store = await openStore();
    final (session, player) = await _open(
      repository,
      store,
      feedMode: true,
      recordHistory: false,
    );

    player.progress(_seconds(30), duration: _seconds(100));
    await session.saveProgress();
    // 沉浸刷剧态不写历史，即使播放了很久。
    expect(store.watched(_show.id), isNull);

    // 点进全屏：立即纳入历史（进度为 0 也会落一条）。
    await session.beginHistoryRecording();
    expect(session.recordHistory, isTrue);
    expect(store.watched(_show.id), isNotNull);
    expect(store.watched(_show.id)!.position, 30);
  });

  test('beginning history at zero still records the drama', () async {
    final repository = _PlaybackRepository();
    final store = await openStore();
    final (session, _) = await _open(
      repository,
      store,
      feedMode: true,
      recordHistory: false,
    );

    // 刚点进全屏、进度还为 0：也要在历史里出现这部剧。
    await session.beginHistoryRecording();
    expect(store.watched(_show.id), isNotNull);
    expect(store.watched(_show.id)!.position, 0);
  });

  test('a paused preopen does not open the next episode', () async {
    final repository = _PlaybackRepository();
    final store = await openStore();
    final standby = FakePlayer();
    final (session, player) = await _open(
      repository,
      store,
      standby: standby,
      autoplay: false,
    );

    await _settle(player);

    expect(repository.preloaded, isEmpty);
    expect(session.standbyIndex, -1);
  });

  test('switching to the waiting episode swaps players at once', () async {
    final repository = _PlaybackRepository();
    final store = await openStore();
    final standby = FakePlayer();
    final (session, player) = await _open(repository, store, standby: standby);
    await _settle(player);

    final switching = session.play(1);

    expect(identical(session.player, standby), isTrue);
    expect(session.ready, isTrue);
    expect(session.paused, isFalse);
    await switching;
    expect(standby.state.playing, isTrue);
    expect(store.watched(_show.id)!.episode, 1);
  });

  test('only buffering that lasts counts as stalled', () async {
    final repository = _PlaybackRepository();
    final store = await openStore();
    final (session, player) = await _open(repository, store);

    player.buffer(true);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    player.buffer(false);
    await Future<void>.delayed(const Duration(milliseconds: 400));
    expect(session.stalled, isFalse);

    player.buffer(true);
    await Future<void>.delayed(const Duration(milliseconds: 600));
    expect(session.stalled, isTrue);
    player.buffer(false);
    expect(session.stalled, isFalse);
  });

  test(
    'paused changes notify listeners on toggle, end, and background',
    () async {
      final repository = _PlaybackRepository();
      final store = await openStore();
      final (session, player) = await _open(repository, store, index: 2);
      final states = <bool>[];
      session.addListener(() => states.add(session.paused));

      session.togglePlayback();
      expect(session.paused, isTrue);
      expect(states, [true]);

      session.togglePlayback();
      expect(session.paused, isFalse);
      expect(states, [true, false]);

      player.progress(_seconds(100), duration: _seconds(100));
      player.finish();
      expect(session.paused, isTrue);
      expect(states, [true, false, true]);

      session.start(2);
      expect(session.paused, isFalse);
      expect(states, [true, false, true, false]);

      session.setForeground(false);
      expect(session.paused, isTrue);
      expect(states, [true, false, true, false, true]);
    },
  );

  test(
    'seamless queue player uses decrypted url and auto-transitions without reopen',
    () async {
      final repository = _PlaybackRepository();
      final store = await openStore();
      final platform = FakeSeamlessPlatform();
      final player = FakePlayer()..platform = platform;
      final session = PlaybackSession(
        repository: repository,
        store: store,
        detail: dramaDetail(_show, count: 3),
        player: player,
        index: 0,
      );
      addTearDown(() async {
        session.dispose();
        await pumpEventQueue();
      });
      await pumpEventQueue();

      expect(player.opened.single.uri, 'https://media.test/1.m3u8?decrypt=1');

      await _settle(player);
      expect(platform.queued, hasLength(1));
      expect(platform.queued.single.url, 'https://media.test/2.m3u8?decrypt=1');
      final tag = platform.queued.single.tag;

      platform.emitTransition(tag, auto: true);
      await pumpEventQueue();

      expect(session.index, 1);
      expect(session.ready, isTrue);
      expect(player.opened, hasLength(1));
      expect(repository.released, contains('session-1'));
      expect(store.watched(_show.id)!.episode, 1);
    },
  );

  test(
    'seamless queue player falls back to the native player on failure',
    () async {
      final repository = _PlaybackRepository();
      final store = await openStore();
      final platform = FakeSeamlessPlatform();
      final player = FakePlayer()..platform = platform;
      final fallback = FakePlayer();
      var created = 0;
      final session = PlaybackSession(
        repository: repository,
        store: store,
        detail: dramaDetail(_show, count: 3),
        player: player,
        nativeFallback: () {
          created++;
          return fallback;
        },
        index: 0,
      );
      addTearDown(() async {
        session.dispose();
        await pumpEventQueue();
      });
      await pumpEventQueue();
      await _settle(player);

      player.fail('decoder init failed');
      await pumpEventQueue();

      expect(created, 1);
      expect(session.player, same(fallback));
      expect(player.disposed, isTrue);
      expect(fallback.opened, hasLength(1));
      expect(fallback.opened.single.uri, 'https://media.test/1.m3u8');
      expect(fallback.state.volume, store.playerVolume.clamp(1.0, 100.0));

      fallback.fail('another error');
      await pumpEventQueue();
      expect(created, 1);
    },
  );

  test(
    'seamless queue player advances queued next episode on manual next',
    () async {
      final repository = _PlaybackRepository();
      final store = await openStore();
      final platform = FakeSeamlessPlatform();
      final player = FakePlayer()..platform = platform;
      final session = PlaybackSession(
        repository: repository,
        store: store,
        detail: dramaDetail(_show, count: 3),
        player: player,
        index: 0,
      );
      addTearDown(() async {
        session.dispose();
        await pumpEventQueue();
      });
      await pumpEventQueue();
      await _settle(player);

      expect(platform.queued, hasLength(1));
      await session.next();
      await pumpEventQueue();

      expect(platform.advanceCalls, 1);
      expect(session.index, 1);
      expect(player.opened, hasLength(1));
      expect(repository.released, contains('session-1'));
    },
  );

  test(
    'sleep at episode end clears queued next episode on seamless player',
    () async {
      final repository = _PlaybackRepository();
      final store = await openStore();
      final platform = FakeSeamlessPlatform();
      final player = FakePlayer()..platform = platform;
      final session = PlaybackSession(
        repository: repository,
        store: store,
        detail: dramaDetail(_show, count: 3),
        player: player,
        index: 0,
      );
      addTearDown(() async {
        session.dispose();
        await pumpEventQueue();
      });
      await pumpEventQueue();
      await _settle(player);

      expect(platform.queued, hasLength(1));
      session.setSleepTimer(episodeEnd: true);
      await pumpEventQueue();

      expect(platform.clearCalls, greaterThanOrEqualTo(1));
      expect(platform.queued, isEmpty);
      expect(repository.released, contains('session-2'));
    },
  );

  test(
    'toggling background playback saves preference and keeps playing in background',
    () async {
      final repository = _PlaybackRepository();
      final store = await openStore();
      final player = FakePlayer();
      final session = PlaybackSession(
        repository: repository,
        store: store,
        detail: dramaDetail(_show, count: 2),
        player: player,
        index: 0,
      );
      addTearDown(() async {
        session.dispose();
        await pumpEventQueue();
      });
      await pumpEventQueue();
      await _settle(player);

      var notifications = 0;
      session.addListener(() => notifications++);

      expect(session.backgroundPlayback, isFalse);
      await session.setBackgroundPlayback(true);
      expect(session.backgroundPlayback, isTrue);
      expect(store.playbackPreferences.backgroundPlayback, isTrue);
      expect(notifications, greaterThan(0));

      session.setForeground(false);
      expect(session.paused, isFalse);
      expect(player.state.playing, isTrue);

      session.setForeground(true);
      await session.setBackgroundPlayback(false);
      expect(session.backgroundPlayback, isFalse);
      expect(store.playbackPreferences.backgroundPlayback, isFalse);

      session.setForeground(false);
      expect(session.paused, isTrue);
      expect(player.state.playing, isFalse);
    },
  );

  test('后台停留后回到前台会重开仍在解析的当前集', () async {
    final store = await openStore();
    final repository = _PlaybackRepository()..resolveGate = Completer();
    final oldThreshold = PlaybackSession.backgroundReloadAfter;
    PlaybackSession.backgroundReloadAfter = const Duration(milliseconds: 10);
    addTearDown(() => PlaybackSession.backgroundReloadAfter = oldThreshold);
    final (session, player) = await _open(repository, store);

    expect(session.loading, isTrue);
    expect(session.error, isNull);
    expect(repository.resolved, hasLength(1));

    session.setForeground(false);
    await Future<void>.delayed(const Duration(milliseconds: 30));
    session.setForeground(true);
    await pumpEventQueue();

    expect(repository.resolved, hasLength(2));
    expect(session.loading, isFalse);
    expect(session.error, isNull);
    expect(player.opened, hasLength(1));
    expect(player.state.playing, isTrue);
  });

  test('短暂切后台不会打断进行中的解析', () async {
    final store = await openStore();
    final repository = _PlaybackRepository()..resolveGate = Completer();
    final (session, _) = await _open(repository, store);

    session.setForeground(false);
    session.setForeground(true);
    await pumpEventQueue();

    expect(repository.resolved, hasLength(1));
    expect(session.loading, isTrue);
  });
}
