import 'dart:convert';
import 'dart:io';

import 'package:duanju_app/follow_state.dart';
import 'package:duanju_app/local_files.dart';
import 'package:duanju_app/local_profiles.dart';
import 'package:duanju_app/local_snapshot.dart';
import 'package:duanju_app/local_store.dart';
import 'package:duanju_app/models.dart';
import 'package:duanju_app/playback_preferences.dart';
import 'package:duanju_app/theme_color.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as path;

import 'support/fakes.dart';
import 'support/source_fixture.dart';

class _FailingFiles extends LocalFiles {
  _FailingFiles(super.root);
  String failure = '';
  int writes = 0;
  bool unreadable = false;

  @override
  Future<List<int>> load(File file) {
    if (unreadable) throw const FileSystemException('读取失败');
    return super.load(file);
  }

  @override
  Future<void> persist(File file, String content) async {
    writes++;
    switch (failure) {
      case 'throw':
        throw const FileSystemException('写入失败');
      case 'after':
        await super.persist(file, content);
        throw const FileSystemException('写入后确认失败');
    }
    return super.persist(file, content);
  }
}

File _file(LocalStore store, String name) =>
    File(path.join(store.files.root.path, name));

Object? _read(LocalStore store, String name) =>
    jsonDecode(_file(store, name).readAsStringSync());

Future<LocalStore> _open([Map<String, Object> initial = const {}]) =>
    openStore(initial, null, temporaryFiles());

String _snapshot(Map<String, Object> values) => jsonEncode({
  'version': 1,
  'values': {
    'profiles': jsonEncode([
      const LocalProfile(id: 'default', name: '管理员', admin: true).toJson(),
    ]),
    ...values,
  },
});

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final first = drama('1', title: '旧资料');
  final second = drama('2', title: '新资料');

  group('migration', () {
    test('a v1 snapshot and standalone settings move into files', () async {
      final store = await _open({
        LocalSnapshot.storageKey: _snapshot({
          'favorites': jsonEncode([first.toJson()]),
          'history': jsonEncode([watching(first, episode: 3).toJson()]),
          'followStates': jsonEncode({
            first.id: {'knownEpisodes': 90, 'readEpisodes': 80},
          }),
          'playback': jsonEncode(const PlaybackPreferences(speed: 2).toJson()),
          'recentSearches': jsonEncode(['剧名']),
          'source': 'hongguo',
          'displayMode': 'pad',
          'themeMode': 'dark',
          'autoExport': true,
          'hideVip': false,
          'mediaHistory': '{}',
          'catalogView': '{}',
        }),
        'themeColor': 'teal',
        'followSystemColor': false,
        'autoExport': true,
        'checkUpdates': false,
        'sideBarExpanded': false,
        'followChecks.default': jsonEncode({
          first.id: [1000, 2],
        }),
        'seriesCandidates.default': '[]',
        'plugin_secret': 'not-ours',
      });
      expect(store.configurationError, isNull);
      expect(store.favorites.single.id, first.id);
      expect(store.watched(first.id)?.episode, 3);
      expect(store.following(first.id)?.newEpisodes, 10);
      expect(store.followChecks[first.id]?.failures, 2);
      expect(store.playbackPreferences.speed, 2);
      expect(store.recentSearches, ['剧名']);
      expect(store.source, 'hongguo');
      expect(store.displayMode, 'pad');
      expect(store.themeMode, 'dark');
      expect(store.themeColor, ThemeColor.teal);
      expect(store.followSystemColor, isFalse);
      expect(store.autoExport, isTrue);
      expect(store.checkUpdates, isFalse);
      expect(store.sideBarExpanded, isFalse);

      expect(store.preferences.getKeys(), {'sideBarExpanded', 'plugin_secret'});
      final settings = await store.files.read('users/default/settings.json');
      expect(settings, isNot(contains('hideVip')));
      expect(settings, isNot(contains('catalogView')));
      expect(
        _file(store, 'users/default/mediaHistory.json').existsSync(),
        false,
      );

      final restarted = await restartStore(store);
      expect(restarted.favorites.single.id, first.id);
      expect(restarted.watched(first.id)?.episode, 3);
      expect(restarted.themeColor, ThemeColor.teal);
      expect(restarted.autoExport, isTrue);
    });

    test('records saved before the snapshot move into files', () async {
      final store = await _open({
        'favorites': jsonEncode([first.toJson()]),
        'history': jsonEncode([watching(first, episode: 3).toJson()]),
        'themeMode': 'dark',
        'plugin_secret': 'not-ours',
      });
      expect(store.configurationError, isNull);
      expect(store.favorites.single.id, first.id);
      expect(store.watched(first.id)?.episode, 3);
      expect(store.themeMode, 'dark');
      expect(store.preferences.getKeys(), {'plugin_secret'});

      await store.toggleFavorite(second);
      final restarted = await restartStore(store);
      expect(restarted.favorites.map((item) => item.id), [second.id, first.id]);
      expect(restarted.watched(first.id)?.episode, 3);
    });

    test('values written by other versions fall back to defaults', () async {
      final store = await _open({
        LocalSnapshot.storageKey: _snapshot({
          'displayMode': 'standard',
          'themeMode': 'sepia',
          'sourceSwitches': 'not json',
          'sourceGateEnabled': false,
          'sourceGateHash': '',
        }),
        'themeColor': 'unknown',
        'miniWindow': '1,2',
      });
      expect(store.configurationError, isNull);
      expect(store.miniWindow, isNull);
      expect(store.playbackPreferences.autoPictureInPicture, isFalse);
      expect(store.displayMode, 'auto');
      expect(store.themeMode, 'system');
      expect(store.themeColor, ThemeColor.star);
      expect(store.sourceEnabled('hongguo'), isTrue);
      expect(store.sourceEnabled('huangdou'), isTrue);
    });

    for (final (name, records) in [
      (
        'an unknown snapshot field',
        {
          LocalSnapshot.storageKey: _snapshot({
            'favorites': jsonEncode([first.toJson()]),
            'newerFeature': 'on',
          }),
        },
      ),
      (
        'unreadable profiles',
        {
          'profiles': 'broken-json',
          'favorites': jsonEncode([first.toJson()]),
        },
      ),
      (
        'an invalid profile',
        {
          'profiles': jsonEncode([
            {
              'id': 'default',
              'name': '管理员',
              'admin': true,
              'sources': [],
              'salt': 'bad',
            },
          ]),
          'favorites': jsonEncode([first.toJson()]),
        },
      ),
    ]) {
      test('$name locks access and keeps the raw records', () async {
        final store = await _open(records);
        expect(store.configurationError, isNotNull);
        expect(store.locked, isTrue);
        expect(store.canDownload, isFalse);
        expect(store.favorites, isEmpty);
        expect(store.sources, isEmpty);
        await expectLater(store.switchProfile('default'), throwsStateError);
        await store.toggleFavorite(second);

        for (final entry in records.entries) {
          expect(store.preferences.get(entry.key), entry.value);
        }
        expect(await store.exportRecoveryData(), contains('旧资料'));
        expect(await store.files.exists(), isFalse);
      });
    }
  });

  group('files', () {
    test('a broken record file is set aside and the rest loads', () async {
      final store = await _open();
      await store.toggleFavorite(first);
      await store.saveWatch(watching(first, position: 15));
      for (final name in ['history.json', 'history.json.bak']) {
        _file(store, 'users/default/$name').writeAsStringSync('{broken');
      }

      final restarted = await restartStore(store);
      expect(restarted.configurationError, isNull);
      expect(restarted.history, isEmpty);
      expect(restarted.favorites.single.id, first.id);
      expect(
        _file(restarted, 'users/default/history.json.corrupt').existsSync(),
        isTrue,
      );
    });

    test('a broken file falls back to its previous version', () async {
      final store = await _open();
      await store.saveWatch(watching(first, position: 15));
      await store.saveWatch(watching(first, position: 20));
      _file(store, 'users/default/history.json').writeAsStringSync('{broken');

      final restarted = await restartStore(store);
      expect(restarted.watched(first.id)?.position, 15);
    });

    test('records that cannot be opened are kept and load later', () async {
      final files = _FailingFiles(temporaryFiles().root);
      final store = await openStore(const {}, null, files);
      await store.toggleFavorite(first);
      await store.saveWatch(watching(first, position: 15));

      files.unreadable = true;
      final restarted = await restartStore(store);
      expect(restarted.configurationError, isNotNull);
      expect(restarted.history, isEmpty);
      expect(
        _file(store, 'users/default/history.json.corrupt').existsSync(),
        isFalse,
      );

      files.unreadable = false;
      await restarted.reload();
      expect(restarted.configurationError, isNull);
      expect(restarted.watched(first.id)?.position, 15);
      expect(restarted.favorites.single.id, first.id);
    });

    test('a broken users file locks access', () async {
      final store = await _open();
      await store.toggleFavorite(first);
      for (final name in ['users.json', 'users.json.bak']) {
        _file(store, name).writeAsStringSync('[]');
      }

      final restarted = await restartStore(store);
      expect(restarted.configurationError, isNotNull);
      expect(restarted.favorites, isEmpty);
      expect(await restarted.exportRecoveryData(), contains('旧资料'));

      _file(store, 'users.json').writeAsStringSync(
        jsonEncode({
          'profiles': [
            const LocalProfile(
              id: 'default',
              name: '管理员',
              admin: true,
            ).toJson(),
          ],
        }),
      );
      await restarted.reload();
      expect(restarted.configurationError, isNull);
      expect(restarted.favorites.single.id, first.id);
    });

    test('an interrupted replacement keeps a complete store', () async {
      final store = await _open();
      await store.toggleFavorite(first);
      final root = store.files.root;

      Directory('${root.path}.new').createSync();
      File(
        path.join('${root.path}.new', 'users', 'default', 'history.json'),
      ).createSync(recursive: true);
      expect((await restartStore(store)).favorites.single.id, first.id);
      expect(Directory('${root.path}.new').existsSync(), isFalse);

      root.renameSync('${root.path}.old');
      expect((await restartStore(store)).favorites.single.id, first.id);
      expect(Directory('${root.path}.old').existsSync(), isFalse);
    });

    test('playback progress rewrites only the history file', () async {
      final store = await _open();
      await store.toggleFavorite(first);
      final favorites = _file(store, 'users/default/favorites.json');
      final states = _file(store, 'users/default/followStates.json');
      final before = (favorites.lastModifiedSync(), states.lastModifiedSync());

      await store.saveWatch(watching(first, position: 15));
      await store.saveWatch(watching(first, position: 20));
      expect((favorites.lastModifiedSync(), states.lastModifiedSync()), before);
      expect(store.watched(first.id)?.position, 20);
    });
  });

  group('failed writes', () {
    Future<LocalStore> launch(_FailingFiles files) =>
        openStore({}, null, files);

    for (final failure in ['throw', 'after']) {
      test('a "$failure" failure leaves memory and disk unchanged', () async {
        final files = _FailingFiles(temporaryFiles().root);
        final store = await launch(files);
        await store.toggleFavorite(first);
        await store.saveWatch(watching(first, position: 15));

        for (final change in <Future<void> Function()>[
          () => store.toggleFavorite(second),
          () => store.clearHistory(),
          () => store.setThemeMode('light'),
          () => store.setPlaybackPreferences(
            const PlaybackPreferences(speed: 2, autoAdvance: false),
          ),
        ]) {
          files.failure = failure;
          await expectLater(change(), throwsStateError);
          files.failure = '';
          for (final current in [store, await restartStore(store)]) {
            expect(current.favorites.map((item) => item.id), [first.id]);
            expect(current.watched(first.id)?.position, 15);
            expect(current.themeMode, 'system');
            expect(current.playbackPreferences.speed, 1);
          }
        }

        await store.toggleFavorite(second);
        expect((await restartStore(store)).favorites, hasLength(2));
      });
    }

    test('a failed backup import keeps every old record', () async {
      final files = _FailingFiles(temporaryFiles().root);
      final store = await launch(files);
      await store.toggleFavorite(first);
      final old = await store.exportBackup();
      final backup = jsonDecode(old) as Map<String, dynamic>;
      ((backup['libraries'] as Map)['default'] as Map)
        ..['favorites'] = [second.toJson()]
        ..['followStates'] = {};
      final content = jsonEncode(backup);

      for (final failure in ['throw', 'after']) {
        files.failure = failure;
        await expectLater(store.importBackup(content), throwsStateError);
        files.failure = '';
        expect(await store.exportBackup(), old);
        expect(await (await restartStore(store)).exportBackup(), old);
      }

      await store.importBackup(content);
      expect((await restartStore(store)).favorites.single.id, second.id);
    });
  });

  group('演员头像回退设置', () {
    test('开关默认开启，用户关闭后仍可持久化', () async {
      final store = await _open();
      expect(store.actorAvatarFallback, isTrue);
      await store.setActorAvatarFallback(false);
      expect((await restartStore(store)).actorAvatarFallback, isFalse);
    });

    test('别名纠正可增删，且不进备份', () async {
      final store = await _open();
      expect(store.actorAliasOverrides, isEmpty);
      await store.setActorAliasOverride('瀬戸 環奈', '濑户环奈');
      expect(store.actorAliasOverrides['瀬戸 環奈'], '濑户环奈');
      final backup = await store.exportBackup();
      expect(backup, isNot(contains('濑户环奈')));
      await store.setActorAliasOverride('瀬戸 環奈', '');
      expect(store.actorAliasOverrides, isEmpty);
    });
  });

  group('backup', () {
    test('a round trip restores records and settings', () async {
      final store = await _open({'plugin_secret': 'stays-local'});
      await store.toggleFavorite(first);
      await store.saveWatch(watching(first, episode: 2, position: 11));
      await store.setThemeMode('dark');
      await store.setFollowSystemColor(false);
      await store.setThemeColor(ThemeColor.violet);
      await store.setAutoExport(true);
      await store.setShareUsage(false);
      final backup = await store.exportBackup();
      expect(backup, isNot(contains('stays-local')));

      await store.toggleFavorite(first);
      await store.clearHistory();
      await store.setThemeMode('light');
      await store.setFollowSystemColor(true);
      await store.setThemeColor(ThemeColor.blue);
      await store.setAutoExport(false);
      await store.setShareUsage(true);
      await store.importBackup(backup);

      final restarted = await restartStore(store);
      expect(restarted.favorites.single.id, first.id);
      expect(restarted.watched(first.id)?.position, 11);
      expect(restarted.themeMode, 'dark');
      expect(restarted.followSystemColor, isFalse);
      expect(restarted.themeColor, ThemeColor.violet);
      expect(restarted.autoExport, isTrue);
      expect(restarted.shareUsage, isFalse);
      expect(restarted.preferences.getString('plugin_secret'), 'stays-local');
    });

    test('actor source keys stay local and out of backups', () async {
      final store = await _open();
      await store.setTmdbApiKey('tmdb-secret-value');
      await store.setThePornDbToken('porndb-secret-value');
      expect(store.tmdbApiKey, 'tmdb-secret-value');
      expect(store.thePornDbToken, 'porndb-secret-value');

      final backup = await store.exportBackup();
      expect(backup, isNot(contains('tmdb-secret-value')));
      expect(backup, isNot(contains('porndb-secret-value')));

      final restarted = await restartStore(store);
      expect(restarted.tmdbApiKey, 'tmdb-secret-value');
      expect(restarted.thePornDbToken, 'porndb-secret-value');
    });

    test('source switches survive a round trip', () async {
      installSourceFixture();
      final store = await _open();
      await store.setSourceEnabled('hongguo', false);
      final backup = jsonDecode(await store.exportBackup()) as Map;
      expect(backup['sourceSwitches'], {'hongguo': false});

      await store.setSourceEnabled('hongguo', true);
      await store.importBackup(jsonEncode(backup));

      final restarted = await restartStore(store);
      expect(restarted.sourceEnabled('hongguo'), isFalse);
    });

    test('dirty source switches are cleaned before export', () async {
      installSourceFixture();
      final store = await _open();
      final settings = _read(store, 'settings.json') as Map<String, dynamic>;
      settings['sourceSwitches'] = {
        for (final id in List.generate(120, (index) => 'src$index')) id: true,
        'BAD/ID': true,
        'hongguo': 'off',
      };
      _file(store, 'settings.json').writeAsStringSync(jsonEncode(settings));

      final restarted = await restartStore(store);
      final backup = jsonDecode(await restarted.exportBackup()) as Map;
      final switches = backup['sourceSwitches'] as Map;
      expect(switches.length, 100);
      expect(switches.values.every((value) => value is bool), isTrue);
      expect(switches.keys.every((key) => validSourceId(key as String)), isTrue);
    });

    test('restore sanitizes dirty source switches instead of failing', () async {
      installSourceFixture();
      final store = await _open();
      final backup = jsonDecode(await store.exportBackup()) as Map;
      backup['sourceSwitches'] = {
        'BAD/ID': true,
        'hongguo': 'off',
        'valid_src': false,
      };
      await store.importBackup(jsonEncode(backup));

      final settings = _read(store, 'settings.json') as Map<String, dynamic>;
      expect(settings['sourceSwitches'], {'valid_src': false});
    });

    test(
      'the admin source order sorts sources and survives a round trip',
      () async {
        installSourceFixture();
        final store = await _open();
        final original = [for (final site in SourceSite.values) site.id];
        await store.setSourceOrder(['guipian', 'hongguo']);
        expect(
          [for (final site in SourceSite.values) site.id],
          [
            'guipian',
            'hongguo',
            ...original.where((id) => id != 'guipian' && id != 'hongguo'),
          ],
        );
        await store.setSourceOrder(['hongguo']);
        expect(store.sourceOrder, ['hongguo', 'guipian']);
        final backup = jsonDecode(await store.exportBackup()) as Map;
        expect(backup['sourceOrder'], ['hongguo', 'guipian']);

        await store.setSourceOrder(['guipian']);
        await store.importBackup(jsonEncode(backup));

        final restarted = await restartStore(store);
        expect(restarted.sourceOrder, ['hongguo', 'guipian']);
        expect(SourceSite.values.take(2).map((site) => site.id), [
          'hongguo',
          'guipian',
        ]);
      },
    );

    test('the backed up module list is offered once after a restore', () async {
      final store = await _open();
      final backup =
          jsonDecode(
                await store.exportBackup(
                  modules: const ['hongguo', '../x', 'hongguo', 'guipian'],
                ),
              )
              as Map;
      expect(backup['modules'], ['hongguo', 'guipian']);
      expect(store.takeRestoredModules(), isEmpty);

      await store.importBackup(jsonEncode(backup));

      expect(store.takeRestoredModules(), ['hongguo', 'guipian']);
      expect(store.takeRestoredModules(), isEmpty);
    });

    test('older backups without newer fields still import', () async {
      final store = await _open();
      await store.toggleFavorite(first);
      final backup = jsonDecode(await store.exportBackup()) as Map;
      for (final key in ['themeMode', 'followSystemColor', 'themeColor']) {
        backup.remove(key);
      }
      backup['autoExport'] = true;
      final library = (backup['libraries'] as Map)['default'] as Map;
      for (final key in ['playback', 'downloadPreferences', 'recentSearches']) {
        library.remove(key);
      }
      library
        ..['hideVip'] = true
        ..['mediaHistory'] = {}
        ..['catalogView'] = {}
        ..['seriesCandidates'] = [];

      await store.toggleFavorite(first);
      await store.setThemeMode('dark');
      await store.setThemeColor(ThemeColor.rose);
      await store.importBackup(jsonEncode(backup));
      expect(store.favorites.single.id, first.id);
      expect(store.themeMode, 'dark');
      expect(store.themeColor, ThemeColor.rose);
      expect(store.autoExport, isFalse);
      expect(
        store.playbackPreferences.toJson(),
        const PlaybackPreferences().toJson(),
      );
    });

    test(
      'cover blur settings restore and older launch flags migrate',
      () async {
        final store = await _open();
        expect(store.blurCoversButton, isTrue);
        expect(store.blurCoversLaunch, 'adult');
        expect(store.blurAllCovers, isTrue);
        await store.setBlurCoversButton(false);
        await store.setBlurCoversLaunch('all');
        await store.setBlurAllCovers(false);
        await store.setExploreBanner(false);
        final backup = jsonDecode(await store.exportBackup()) as Map;

        await store.setBlurCoversButton(true);
        await store.setBlurCoversLaunch('off');
        await store.setBlurAllCovers(true);
        await store.setExploreBanner(true);
        await store.importBackup(jsonEncode(backup));
        expect(store.blurCoversButton, isFalse);
        expect(store.blurCoversLaunch, 'all');
        expect(store.blurAllCovers, isFalse);
        expect(store.exploreBanner, isFalse);

        backup
          ..remove('blurCoversLaunch')
          ..['blurCoversOnLaunch'] = true;
        await store.importBackup(jsonEncode(backup));
        expect(store.blurCoversLaunch, 'all');

        backup['blurCoversOnLaunch'] = false;
        await store.importBackup(jsonEncode(backup));
        expect(store.blurCoversLaunch, 'off');

        backup['blurCoversLaunch'] = 'blurry';
        await expectLater(
          store.importBackup(jsonEncode(backup)),
          throwsFormatException,
        );
      },
    );

    test('device link records from older versions are ignored', () async {
      final store = await _open();
      await store.toggleFavorite(first);
      final backup = jsonDecode(await store.exportBackup()) as Map;
      final library = (backup['libraries'] as Map)['default'] as Map;
      expect(library, isNot(contains('followSync')));
      library['followSync'] = [
        {'id': 'broken'},
      ];

      await store.toggleFavorite(first);
      await store.importBackup(jsonEncode(backup));
      expect(store.favorites.single.id, first.id);
      expect(
        jsonEncode(await store.files.dump()),
        isNot(contains('followSync')),
      );
    });

    for (final (name, change) in <(String, void Function(Map))>[
      ('another app', (data) => data['app'] = 'other'),
      ('an unknown theme mode', (data) => data['themeMode'] = 'sepia'),
      ('an unknown theme color', (data) => data['themeColor'] = 'gold'),
      ('a non-boolean setting', (data) => data['checkUpdates'] = 'yes'),
      ('a malformed module list', (data) => data['modules'] = ['../x']),
      ('a malformed source order', (data) => data['sourceOrder'] = ['../x']),
      (
        'a profile id with a path',
        (data) => (data['profiles'] as List).add({
          'id': '../escape',
          'name': '坏数据',
          'admin': false,
          'sources': [],
        }),
      ),
    ]) {
      test('a backup from $name is rejected before anything changes', () async {
        final store = await _open();
        await store.toggleFavorite(first);
        final old = await store.exportBackup();
        final data = jsonDecode(old) as Map;
        change(data);
        await expectLater(
          store.importBackup(jsonEncode(data)),
          throwsA(anything),
        );
        expect(await store.exportBackup(), old);
      });
    }
  });

  group('follows', () {
    test('three-state records from older versions still load', () async {
      final store = await _open({
        LocalSnapshot.storageKey: _snapshot({
          'favorites': jsonEncode([first.toJson(), second.toJson()]),
          'followStates': jsonEncode({
            first.id: {
              'status': 'watched',
              'manuallyWatched': true,
              'knownEpisodes': 90,
              'readEpisodes': 80,
            },
            second.id: {
              'status': 'planned',
              'manuallyWatched': false,
              'knownEpisodes': 80,
              'readEpisodes': 80,
            },
          }),
          'lanRecords': '{}',
          'profile.viewer.lanSettings': '{}',
        }),
      });
      expect(store.configurationError, isNull);
      expect(store.following(first.id)?.newEpisodes, 10);
      expect(store.following(second.id)?.hasUpdates, isFalse);

      await store.markUpdatesRead(first.id);
      final dump = jsonEncode(await store.files.dump());
      expect(dump, isNot(contains('lanRecords')));
      expect(dump, isNot(contains('lanSettings')));
      final states = _read(store, 'users/default/followStates.json') as Map;
      expect(states[first.id], {'knownEpisodes': 90, 'readEpisodes': 90});
      expect(
        (await restartStore(store)).following(first.id)?.hasUpdates,
        isFalse,
      );
    });

    test('new episodes stay marked until read, not until watched', () async {
      final store = await _open();
      await store.toggleFavorite(first);
      expect(store.following(first.id)?.hasUpdates, isFalse);

      await store.refreshDrama(drama('1', title: '旧资料', episodes: 86));
      expect(store.following(first.id)?.newEpisodes, 6);
      await store.saveWatch(watching(first, episode: 86));
      expect(store.following(first.id)?.newEpisodes, 6);

      await store.markUpdatesRead(first.id);
      expect(store.following(first.id)?.hasUpdates, isFalse);
      await store.refreshDrama(drama('1', title: '旧资料', episodes: 80));
      expect(store.following(first.id)?.hasUpdates, isFalse);
    });

    test('follow checks keep only followed dramas', () async {
      final store = await _open();
      await store.toggleFavorite(first);
      await store.saveFollowChecks({
        first.id: FollowCheck(DateTime(2026, 10, 30)),
        second.id: FollowCheck(DateTime(2026, 10, 30), failures: 1),
      }, epoch: store.profileEpoch);
      final restarted = await restartStore(store);
      expect(restarted.followChecks.keys, [first.id]);
    });

    test('unfollowing skips switched-off sources and keeps them', () async {
      final store = await _open();
      final third = drama('3', title: '第三部');
      for (final item in [first, second, third]) {
        await store.toggleFavorite(item);
      }
      await store.saveWatch(watching(first));
      await store.setSourceEnabled('hongguo', false);
      await store.removeFavorites({first.id});
      await store.setSourceEnabled('hongguo', true);
      expect(store.favorites, hasLength(3));

      await store.removeFavorites({first.id, third.id, 'hongguo:missing'});
      expect(store.favorites.map((item) => item.id), [second.id]);
      expect(store.following(first.id), isNull);
      expect(store.watched(first.id), isNotNull);
      expect((await restartStore(store)).favorites.single.id, second.id);
    });
  });

  group('history', () {
    test(
      'removing entries skips switched-off sources and keeps them',
      () async {
        final store = await _open();
        final third = drama('3', title: '第三部');
        for (final item in [first, second, third]) {
          await store.saveWatch(watching(item));
        }
        await store.setSourceEnabled('hongguo', false);
        await store.removeHistory({first.id});
        await store.setSourceEnabled('hongguo', true);
        expect(store.history, hasLength(3));

        await store.removeHistory({first.id, third.id, 'hongguo:missing'});
        expect(store.history.map((entry) => entry.drama.id), [second.id]);
        expect((await restartStore(store)).history.single.drama.id, second.id);
      },
    );

    test('quiet saves only notify when the visible history changes', () async {
      final store = await _open();
      var notified = 0;
      store.addListener(() => notified++);
      var minute = 0;
      Future<void> save(Drama item, {int episode = 1, bool quiet = true}) =>
          store.saveWatch(
            WatchEntry(
              drama: item,
              episode: episode,
              position: 10.0 + minute,
              duration: 100,
              updatedAt: DateTime(2026, 10, 20, 0, minute++),
            ),
            quiet: quiet,
          );

      await save(first);
      expect(notified, 1);
      await save(first);
      expect(notified, 1);
      expect(store.watched(first.id)?.position, 11);
      await save(first, episode: 2);
      expect(notified, 2);
      await save(second);
      expect(notified, 3);
      await save(first, episode: 2);
      expect(notified, 4);
      await save(first, episode: 2, quiet: false);
      expect(notified, 5);
      expect((await restartStore(store)).watched(first.id)?.position, 15);
    });
  });

  test('a recent search can be forgotten on its own', () async {
    final store = await _open();
    for (final query in ['甲', '乙', '丙']) {
      await store.rememberSearch(query);
    }
    await store.forgetSearch('乙');
    expect(store.recentSearches, ['丙', '甲']);
    final restarted = await restartStore(store);
    expect(restarted.recentSearches, ['丙', '甲']);
  });

  test('recent searches keep up to 100 entries across backups', () async {
    final store = await _open();
    for (var i = 1; i <= 105; i++) {
      await store.rememberSearch('关键词$i');
    }
    expect(store.recentSearches.length, 100);
    expect(store.recentSearches.first, '关键词105');
    expect(store.recentSearches.last, '关键词6');

    final backup = jsonDecode(await store.exportBackup()) as Map;
    await store.clearRecentSearches();
    await store.importBackup(jsonEncode(backup));
    expect(store.recentSearches.length, 100);
    expect(store.recentSearches.first, '关键词105');
    expect(store.recentSearches.last, '关键词6');

    final library = (backup['libraries'] as Map)['default'] as Map;
    library['recentSearches'] = [for (var i = 0; i <= 100; i++) '词$i'];
    await expectLater(
      store.importBackup(jsonEncode(backup)),
      throwsFormatException,
    );
  });

  test('erasing all data clears preferences and blocks later writes', () async {
    final store = await _open({'plugin_secret': 'gone'});
    final leftover = await store.eraseAll(() async {
      await store.files.root.delete(recursive: true);
      return ['locked.log'];
    });
    expect(leftover, ['locked.log']);
    expect(store.preferences.getKeys(), isEmpty);
    await store.setCheckUpdates(false);
    expect(store.files.root.existsSync(), isFalse);
  });

  group('saved proxy editing', () {
    test('replaceSavedProxy edits in place without adding an entry', () async {
      final store = await _open();
      await store.addSavedProxy('http://192.168.3.11:7890');
      await store.addSavedProxy('http://192.168.3.11:789');
      await store.addSavedProxy('http://192.168.3.8:1082');
      // addSavedProxy 每次插到最前，加入后列表: [1082, 789, 7890]。
      // 就地编辑 789 -> http://192.168.3.11:9999，保持它的位置不变。
      await store.replaceSavedProxy(
        'http://192.168.3.11:789',
        'http://192.168.3.11:9999',
      );
      expect(store.savedProxies, [
        'http://192.168.3.8:1082',
        'http://192.168.3.11:9999',
        'http://192.168.3.11:7890',
      ]);
    });

    test('replaceSavedProxy de-duplicates when new address already exists', () async {
      final store = await _open();
      await store.addSavedProxy('http://a:1');
      await store.addSavedProxy('http://b:2');
      // 把 b:2 改成已存在的 a:1，不应出现两条 a:1，也不该多出条目。
      await store.replaceSavedProxy('http://b:2', 'http://a:1');
      expect(store.savedProxies, ['http://a:1']);
    });

    test('replaceSavedProxy is a no-op for unknown or unchanged address', () async {
      final store = await _open();
      await store.addSavedProxy('http://a:1');
      await store.replaceSavedProxy('http://missing:9', 'http://x:9');
      await store.replaceSavedProxy('http://a:1', 'http://a:1');
      expect(store.savedProxies, ['http://a:1']);
    });
  });

  group('baibaoUnlocked', () {
    Map<String, dynamic> settingsOf(LocalStore store) =>
        jsonDecode(_file(store, 'settings.json').readAsStringSync())
            as Map<String, dynamic>;

    void writeSettings(LocalStore store, Map<String, dynamic> data) =>
        _file(store, 'settings.json').writeAsStringSync(jsonEncode(data));

    test('普通百宝袋码解锁 30 天内有效，超过 30 天失效', () async {
      final files = temporaryFiles();
      var store = await openStore(const {}, null, files);
      await store.setBaibaoUnlocked();
      expect(store.baibaoUnlocked, isTrue);

      final data = settingsOf(store);
      data['baibaoUnlockedAt'] =
          DateTime.now().millisecondsSinceEpoch -
          const Duration(days: 31).inMilliseconds;
      writeSettings(store, data);

      store = await openStore(const {}, null, files);
      expect(store.baibaoUnlocked, isFalse);
    });

    test('超级密码/Token 永久解锁不受 30 天限制', () async {
      final files = temporaryFiles();
      var store = await openStore(const {}, null, files);
      await store.setBaibaoUnlocked();
      await store.setBaibaoUnlockedForever();

      final data = settingsOf(store);
      data['baibaoUnlockedAt'] =
          DateTime.now().millisecondsSinceEpoch -
          const Duration(days: 90).inMilliseconds;
      writeSettings(store, data);

      store = await openStore(const {}, null, files);
      expect(store.baibaoUnlocked, isTrue);
    });

    test('普通码只解锁普通视图，不解锁限制级权限', () async {
      final store = await openStore();
      await store.setBaibaoUnlocked();
      expect(store.baibaoUnlocked, isTrue);
      expect(store.baibaoFullUnlocked, isFalse);
    });

    test('含限制码解锁 30 天，到期后两者都失效', () async {
      final files = temporaryFiles();
      var store = await openStore(const {}, null, files);
      await store.setBaibaoFullUnlocked();
      expect(store.baibaoUnlocked, isTrue);
      expect(store.baibaoFullUnlocked, isTrue);

      final data = settingsOf(store);
      data['baibaoFullUnlockedAt'] =
          DateTime.now().millisecondsSinceEpoch -
          const Duration(days: 31).inMilliseconds;
      writeSettings(store, data);

      store = await openStore(const {}, null, files);
      expect(store.baibaoUnlocked, isFalse);
      expect(store.baibaoFullUnlocked, isFalse);
    });

    test('普通升级为含限制级时，30 天从升级那一刻重新算起', () async {
      final files = temporaryFiles();
      var store = await openStore(const {}, null, files);
      await store.setBaibaoUnlocked();
      // 模拟普通码已经用了 29 天，此时升级为含限制级。
      final data = settingsOf(store);
      data['baibaoUnlockedAt'] =
          DateTime.now().millisecondsSinceEpoch -
          const Duration(days: 29).inMilliseconds;
      writeSettings(store, data);

      store = await openStore(const {}, null, files);
      final beforeUpgrade = DateTime.now().millisecondsSinceEpoch;
      await store.setBaibaoFullUnlocked();
      final upgradedAt = settingsOf(store)['baibaoFullUnlockedAt'];
      expect(upgradedAt, isA<int>());
      expect((upgradedAt as int) >= beforeUpgrade, isTrue);

      // 原普通码时间戳已超 30 天：升级后的 30 天不受旧时间影响。
      final expired = settingsOf(store);
      expired['baibaoUnlockedAt'] =
          DateTime.now().millisecondsSinceEpoch -
          const Duration(days: 35).inMilliseconds;
      writeSettings(store, expired);

      store = await openStore(const {}, null, files);
      expect(store.baibaoUnlocked, isTrue);
      expect(store.baibaoFullUnlocked, isTrue);
    });

    test('Token 登录态解锁含限制级，退出后回落到上锁状态', () async {
      final store = await openStore();
      expect(store.baibaoUnlocked, isFalse);
      expect(store.baibaoFullUnlocked, isFalse);

      await store.setBaibaoTokenUnlocked(true);
      expect(store.baibaoUnlocked, isTrue);
      expect(store.baibaoFullUnlocked, isTrue);

      await store.setBaibaoTokenUnlocked(false);
      expect(store.baibaoUnlocked, isFalse);
      expect(store.baibaoFullUnlocked, isFalse);
    });

    test('Token 登录态退出后回落原本的普通/含限制/超级密码档位', () async {
      // 原本是普通码：退出 Token 后恢复普通（不含限制级）。
      final plainFiles = temporaryFiles();
      var plain = await openStore(const {}, null, plainFiles);
      await plain.setBaibaoUnlocked();
      await plain.setBaibaoTokenUnlocked(true);
      expect(plain.baibaoFullUnlocked, isTrue);
      await plain.setBaibaoTokenUnlocked(false);
      plain = await openStore(const {}, null, plainFiles);
      expect(plain.baibaoUnlocked, isTrue);
      expect(plain.baibaoFullUnlocked, isFalse);

      // 原本是含限制码：退出 Token 后仍含限制级。
      final fullFiles = temporaryFiles();
      var full = await openStore(const {}, null, fullFiles);
      await full.setBaibaoFullUnlocked();
      await full.setBaibaoTokenUnlocked(true);
      await full.setBaibaoTokenUnlocked(false);
      full = await openStore(const {}, null, fullFiles);
      expect(full.baibaoUnlocked, isTrue);
      expect(full.baibaoFullUnlocked, isTrue);

      // 原本是超级密码永久解锁：退出 Token 后仍永久含限制级。
      final foreverFiles = temporaryFiles();
      var forever = await openStore(const {}, null, foreverFiles);
      await forever.setBaibaoUnlockedForever();
      await forever.setBaibaoTokenUnlocked(true);
      await forever.setBaibaoTokenUnlocked(false);
      forever = await openStore(const {}, null, foreverFiles);
      expect(forever.baibaoUnlocked, isTrue);
      expect(forever.baibaoFullUnlocked, isTrue);
    });

    test('旧版永久 true 标记迁移为从现在起 30 天', () async {
      final files = temporaryFiles();
      final seed = await openStore(const {}, null, files);
      final data = settingsOf(seed);
      data['baibaoUnlocked'] = true;
      writeSettings(seed, data);

      final store = await openStore(const {}, null, files);
      expect(store.baibaoUnlocked, isTrue);
      expect(store.baibaoFullUnlocked, isTrue);
      final migrated = settingsOf(store);
      expect(migrated['baibaoUnlocked'], isNull);
      expect(migrated['baibaoUnlockedAt'], isA<int>());
      expect(migrated['baibaoFullUnlockedAt'], isA<int>());
    });
  });

  group('启动页与推荐入口', () {
    Map<String, dynamic> settingsOf(LocalStore store) =>
        jsonDecode(_file(store, 'settings.json').readAsStringSync())
            as Map<String, dynamic>;

    void writeSettings(LocalStore store, Map<String, dynamic> data) =>
        _file(store, 'settings.json').writeAsStringSync(jsonEncode(data));

    test('关闭推荐入口时，启动页为推荐则同步回首页并写入存储', () async {
      final store = await _open();
      await store.setStartupTab('recommend');
      expect(store.startupTab, 'recommend');

      await store.setShowRecommendTab(false);
      expect(store.showRecommendTab, isFalse);
      expect(store.startupTab, 'explore');
      expect(settingsOf(store)['startupTab'], 'explore');
      expect(settingsOf(store)['showRecommendTab'], isFalse);
    });

    test('关闭推荐入口时，非推荐启动页保持不变', () async {
      final store = await _open();
      await store.setStartupTab('find');
      await store.setShowRecommendTab(false);
      expect(store.startupTab, 'find');
    });

    test('历史数据中推荐入口已关但启动页仍是推荐时回退首页', () async {
      final files = temporaryFiles();
      final seed = await openStore(const {}, null, files);
      final data = settingsOf(seed);
      data['showRecommendTab'] = false;
      data['startupTab'] = 'recommend';
      writeSettings(seed, data);

      final store = await openStore(const {}, null, files);
      expect(store.showRecommendTab, isFalse);
      expect(store.startupTab, 'explore');
    });

    test('重新开启推荐入口后启动页保持首页，手动选择推荐后生效', () async {
      final store = await _open();
      await store.setStartupTab('recommend');
      await store.setShowRecommendTab(false);
      await store.setShowRecommendTab(true);
      expect(store.startupTab, 'explore');
      await store.setStartupTab('recommend');
      expect(store.startupTab, 'recommend');
    });
  });
}
