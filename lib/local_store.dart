import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'actress.dart';
import 'app_language.dart';
import 'diary_service.dart';
import 'download_preferences.dart';
import 'follow_state.dart';
import 'local_files.dart';
import 'local_profiles.dart';
import 'local_snapshot.dart';
import 'models.dart';
import 'playback_preferences.dart';
import 'proxy_ping.dart';
import 'theme_color.dart';
import 'webdav_sync_data.dart';

const _usersFile = LocalFiles.marker;
const _settingsFile = 'settings.json';
const _displayModes = {'auto', 'television', 'phone', 'pad', 'window'};
const _themeModes = {'light', 'dark', 'system'};
const _languages = {'system', 'zh', 'en'};
const _startupTabs = {'explore', 'recommend', 'search', 'find', 'mine'};
// 推荐沉浸刷剧「首屏数据就绪即预热前两剧」(B1) 的模式：
// off=关闭（默认，不改变现有行为）；auto=仅代理打开时预热；on=总是预热。
const _feedPreheatModes = {'off', 'auto', 'on'};
// B1 预热强度（仅影响推荐沉浸刷剧的预热深度，与预开下一集/长视频预缓冲无关）：
// light=仅详情/季列表（默认，现有行为）；medium=再加首集播放地址（不拉流）；
// deep=完整预热含 preload 拉流。
const _feedPreheatDepths = {'light', 'medium', 'deep'};
Map<String, String> get coverBlurLaunchModes => {
  'off': tr('关闭'),
  'adult': tr('仅限制级'),
  'all': tr('全部'),
};
const _movedFlags = {
  'followSystemColor': 'followSystemColor',
  'checkUpdates': 'checkUpdates',
  'shareUsage': 'shareUsage',
  'autoExport': 'exportAfterDownload',
  'deleteAfterAutoExport': 'deleteAfterAutoExport',
  'deleteAfterManualExport': 'deleteAfterManualExport',
  'televisionKeyboard': 'televisionKeyboard',
};
const _movedTexts = {'themeColor', 'ignoredUpdate'};
const _backupFlags = {
  'checkUpdates',
  'shareUsage',
  'exportAfterDownload',
  'deleteAfterAutoExport',
  'deleteAfterManualExport',
  'televisionKeyboard',
  'historyTab',
  'showRecommendTab',
  'exploreBanner',
  'slidePages',
  'pureBlack',
  'blurCoversButton',
  'blurCoversOnLaunch',
  'blurAllCovers',
};
String get _blocked => tr('本地用户配置损坏，已锁定访问。原始记录已保留，请重新读取或从备份恢复。');
String get _unreadable =>
    tr('读写本地记录时系统报错，已锁定访问，原有记录已保留。请稍后重新读取；反复出现时请查看日记里的报错内容。');

String _userFile(String id, String name) => 'users/$id/$name.json';

/// 代理连通性检测的默认目标地址：新安装且从未设置时生效；用户主动清空（存空串）后不再兜底。
const String defaultProxyPingTarget = 'https://www.google.com';

List<Object?> _list(Object? value) => value is List ? value : const [];
Map<String, Object?> _map(Object? value) =>
    value is Map ? Map<String, Object?>.from(value) : {};

/// 只保留合法的站源开关：键需符合站源 ID 规则、值为 bool、最多 100 项。
/// 旧版迁移、历史恢复或长期安装模块可能留下脏数据，统一在加载、读写和
/// 备份导出/恢复时清洗，避免非法开关阻断整个备份流程。
Map<String, bool> _sanitizeSourceSwitches(Object? value) {
  if (value is! Map) return {};
  final result = <String, bool>{};
  for (final entry in value.entries) {
    if (result.length >= 100) break;
    if (entry.key is String &&
        validSourceId(entry.key as String) &&
        entry.value is bool) {
      result[entry.key as String] = entry.value as bool;
    }
  }
  return result;
}
Iterable<Map<String, dynamic>> _rows(Object? value) =>
    _list(value).whereType<Map>().map(Map<String, dynamic>.from);

class LocalStore extends ChangeNotifier {
  LocalStore._(this.preferences, this.files, this._pinHasher);

  static Future<LocalStore> open(
    SharedPreferences preferences,
    LocalFiles files, {
    Future<String> Function(String, String)? pinHasher,
  }) async {
    final store = LocalStore._(preferences, files, pinHasher ?? hashProfilePin);
    await store._initialize();
    return store;
  }

  final SharedPreferences preferences;
  final LocalFiles files;
  final Future<String> Function(String pin, String salt) _pinHasher;
  final Map<String, WatchEntry> _history = {};
  final Map<String, Drama> _favorites = {};
  final Map<String, FavoriteActress> _favoriteActresses = {};
  final Map<String, FollowState> _followStates = {};
  Map<String, FollowCheck> _followChecks = {};
  SyncMeta _syncMeta = const SyncMeta();
  final List<void Function(bool immediate)> _syncListeners = [];
  Map<String, Object?> _settings = {};
  Map<String, Object?> _userSettings = {};
  Future<void> _writes = Future<void>.value();
  List<LocalProfile> _profiles = [];
  String _current = 'default';
  bool? _forceLogin;
  bool _locked = false;
  bool _adultUnlocked = true;
  bool _disposed = false;
  bool _erased = false;
  String? _configurationError;
  int _epoch = 0;
  int _failures = 0;
  DateTime _retryAfter = DateTime(2000);

  Future<void> _initialize() async {
    try {
      await _load();
    } on FileSystemException catch (error) {
      DiaryService.add('[存储] 读写本地记录失败，原有记录已保留：$error');
      _block(_unreadable);
    }
  }

  Future<void> _load() async {
    try {
      if (!await files.exists()) await _migrate();
    } on FileSystemException {
      rethrow;
    } catch (_) {
      _block(_blocked);
      return;
    }
    _settings = await _readMap(_settingsFile);
    // 清洗历史遗留的非法站源开关，避免导出备份时被 validateBackup 拒绝。
    final rawSwitches = _settings['sourceSwitches'];
    final cleanSwitches = _sanitizeSourceSwitches(rawSwitches);
    final rawMap = rawSwitches is Map ? rawSwitches : const <Object?, Object?>{};
    if (rawMap.length != cleanSwitches.length ||
        cleanSwitches.entries.any((entry) => rawMap[entry.key] != entry.value)) {
      final migrated = {..._settings, 'sourceSwitches': cleanSwitches};
      _settings = migrated;
      try {
        await _write(_settingsFile, migrated);
      } catch (_) {
        // 写盘失败不影响本次内存中的清洗结果。
      }
    }
    // 旧版永久解锁标记迁移：旧数据只有 bool true，无法区分来源，
    // 升级后按“从现在起 30 天”处理，避免老用户升级当天被直接判过期。
    if (_settings['baibaoUnlocked'] == true &&
        _settings['baibaoUnlockedForever'] != true &&
        _settings['baibaoUnlockedAt'] is! int) {
      final now = DateTime.now().millisecondsSinceEpoch;
      final migrated = {
        ..._settings,
        'baibaoUnlockedAt': now,
        // 旧版不区分权限级别，按“含限制级”宽限 30 天处理。
        'baibaoFullUnlockedAt': now,
      }..remove('baibaoUnlocked');
      _settings = migrated;
      try {
        await _write(_settingsFile, migrated);
      } catch (_) {
        // 写盘失败不影响本次内存中的迁移结果。
      }
    }
    SourceSite.arrange(sourceOrder);
    // 每次启动/重新加载都重置成人片源解锁态：锁开着→启动即锁定，锁关着→默认解锁。
    _adultUnlocked = !adultLockEnabled;
    try {
      final users = await files.read(_usersFile);
      if (users is! Map) throw FormatException(tr('用户配置无效'));
      _profiles = _readProfiles(users['profiles']);
      _current = users['active'] is String
          ? users['active'] as String
          : 'default';
      _forceLogin = users['forceLogin'] is bool
          ? users['forceLogin'] as bool
          : null;
    } on FileSystemException {
      rethrow;
    } catch (_) {
      _block(_blocked);
      return;
    }
    if (!_profiles.any((profile) => profile.id == _current)) {
      _current = _profiles.firstWhere((profile) => profile.admin).id;
    }
    _configurationError = null;
    _locked = forceLogin && profile.protected;
    await _loadUser();
  }

  Future<void> _migrate() async {
    final snapshot = LocalSnapshot(preferences);
    String? text(String key) => snapshot.getString(key);
    T decoded<T>(String? raw, T fallback) {
      try {
        final value = raw == null ? null : jsonDecode(raw);
        return value is T ? value : fallback;
      } catch (_) {
        return fallback;
      }
    }

    String key(String name, String id) =>
        id == 'default' ? name : 'profile.$id.$name';
    final rawProfiles = text('profiles');
    if (rawProfiles == null &&
        (text('activeProfile') != null ||
            snapshot.values.keys.any((key) => key.startsWith('profile.')))) {
      throw FormatException(tr('已有用户配置缺失'));
    }
    final profiles = rawProfiles == null
        ? [LocalProfile(id: 'default', name: tr('管理员'), admin: true)]
        : _readProfiles(jsonDecode(rawProfiles));
    final contents = <String, Object?>{
      _settingsFile: {
        'displayMode': ?text('displayMode'),
        'themeMode': ?text('themeMode'),
        'sourceSwitches': decoded<Map>(text('sourceSwitches'), {}),
        for (final entry in _movedFlags.entries)
          if (preferences.get(entry.key) case final bool value)
            entry.value: value,
        for (final name in _movedTexts)
          if (preferences.get(name) case final String value) name: value,
      },
      _usersFile: {
        'profiles': [for (final profile in profiles) profile.toJson()],
        'active': text('activeProfile') ?? 'default',
        'forceLogin': ?snapshot.getBool('forceLogin'),
      },
    };
    for (final profile in profiles) {
      final id = profile.id;
      final checks = preferences.get('followChecks.$id');
      contents.addAll({
        _userFile(id, 'history'): readJsonList(text(key('history', id))),
        _userFile(id, 'favorites'): readJsonList(text(key('favorites', id))),
        _userFile(id, 'followStates'): decoded<Map>(
          text(key('followStates', id)),
          {},
        ),
        _userFile(id, 'followChecks'): decoded<Map>(
          checks is String ? checks : null,
          {},
        ),
        _userFile(id, 'settings'): {
          'source': ?text(key('source', id)),
          'playback': decoded<Map>(text(key('playback', id)), {}),
          'downloadPreferences': decoded<Map>(
            text(key('downloadPreferences', id)),
            {},
          ),
          'recentSearches': decoded<List>(text(key('recentSearches', id)), []),
        },
      });
    }
    await files.replaceAll(contents);
    await _removeLegacy();
  }

  Future<void> _removeLegacy() async {
    for (final key in preferences.getKeys().toList()) {
      if (LocalSnapshot.legacy(key) ||
          _movedFlags.containsKey(key) ||
          _movedTexts.contains(key)) {
        await preferences.remove(key);
      }
    }
  }

  Future<Object?> _readFile(String name) async {
    try {
      return await files.read(name);
    } on FormatException {
      DiaryService.add('[存储] $name 内容无法解析，已改名保留，按空记录继续');
      await files.quarantine(name).catchError((Object _) {});
      return null;
    }
  }

  Future<Map<String, Object?>> _readMap(String name) async =>
      _map(await _readFile(name));

  Future<void> _loadUser() async {
    _history.clear();
    _favorites.clear();
    _favoriteActresses.clear();
    _followStates.clear();
    _followChecks = {};
    _syncMeta = const SyncMeta();
    _userSettings = {};
    if (_configurationError != null) return;
    final id = _current;
    _userSettings = await _readMap(_userFile(id, 'settings'));
    for (final row in _rows(await _readFile(_userFile(id, 'history')))) {
      try {
        final entry = WatchEntry.fromJson(row);
        _history[entry.drama.id] = entry;
      } catch (_) {}
    }
    for (final row in _rows(await _readFile(_userFile(id, 'favorites')))) {
      try {
        final drama = Drama.fromJson(row);
        _favorites[drama.id] = drama;
      } catch (_) {}
    }
    for (final row in _rows(
      await _readFile(_userFile(id, 'favoriteActresses')),
    )) {
      try {
        final actress = FavoriteActress.fromJson(row);
        if (actress.actress.id.isNotEmpty) {
          _favoriteActresses[actress.key] = actress;
        }
      } catch (_) {}
    }
    final states = _map(await _readFile(_userFile(id, 'followStates')));
    for (final drama in _favorites.values) {
      try {
        _followStates[drama.id] = FollowState.fromJson(
          Map<String, dynamic>.from(states[drama.id] as Map),
        );
      } catch (_) {
        _followStates[drama.id] = FollowState.initial(drama);
      }
    }
    final checks = _map(await _readFile(_userFile(id, 'followChecks')));
    for (final entry in checks.entries) {
      try {
        _followChecks[entry.key] = FollowCheck.fromJson(entry.value);
      } catch (_) {}
    }
    try {
      _syncMeta = SyncMeta.fromJson(await _readFile(_userFile(id, 'syncMeta')));
    } catch (_) {
      _syncMeta = const SyncMeta();
    }
  }

  static List<LocalProfile> _readProfiles(dynamic records) {
    final profiles = (records as List)
        .map(
          (row) => LocalProfile.fromJson(Map<String, dynamic>.from(row as Map)),
        )
        .toList();
    if (profiles.isEmpty ||
        profiles.length > 20 ||
        profiles.map((profile) => profile.id).toSet().length !=
            profiles.length ||
        profiles.where((profile) => profile.admin).length != 1 ||
        (profiles.length > 1 &&
            !profiles.firstWhere((profile) => profile.admin).protected)) {
      throw FormatException(tr('用户配置无效'));
    }
    return profiles;
  }

  void _block(String message) {
    _configurationError = message;
    _locked = true;
    _profiles = [
      LocalProfile(id: 'default', name: tr('配置待恢复'), download: false),
    ];
    _current = 'default';
    _forceLogin = null;
    _history.clear();
    _favorites.clear();
    _favoriteActresses.clear();
    _followStates.clear();
    _followChecks = {};
    _syncMeta = const SyncMeta();
    _userSettings = {};
    _epoch++;
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  void addSyncListener(void Function(bool immediate) listener) {
    _syncListeners.add(listener);
  }

  void removeSyncListener(void Function(bool immediate) listener) {
    _syncListeners.remove(listener);
  }

  void _notifySync({required bool immediate}) {
    if (_disposed) return;
    for (final listener in List.of(_syncListeners)) {
      listener(immediate);
    }
  }

  void sourcesChanged() => _notify();

  ({Map<String, int> follows, Map<String, int> history})
  missingSourceRecords() {
    Map<String, int> count(Iterable<String> sources) {
      final counts = <String, int>{};
      for (final source in sources) {
        if (!SourceSite.isAvailable(source)) {
          counts[source] = (counts[source] ?? 0) + 1;
        }
      }
      return counts;
    }

    if (locked) return (follows: const {}, history: const {});
    return (
      follows: count(_favorites.values.map((drama) => drama.source)),
      history: count(_history.values.map((entry) => entry.drama.source)),
    );
  }

  Future<void> _write(String name, Object? value) async {
    try {
      await files.write(name, value);
    } catch (_) {
      throw StateError(tr('未能保存，原有记录已保留；请检查存储空间和权限后重试'));
    }
  }

  String? get configurationError => _configurationError;
  List<LocalProfile> get profiles => List.unmodifiable(_profiles);
  LocalProfile get profile =>
      _profiles.firstWhere((profile) => profile.id == _current);
  bool get locked => _locked || _configurationError != null;
  int get profileEpoch => _epoch;
  bool get forceLogin {
    if (_configurationError != null) return true;
    final admin = _profiles.firstWhere((profile) => profile.admin);
    return _forceLogin ?? admin.protected;
  }

  bool get canDownload => !locked && (profile.admin || profile.download);
  bool get canBrowse => !locked && (profile.admin || profile.browse);
  bool get canManageOtherFollows =>
      !locked && profile.admin && _profiles.any((profile) => !profile.admin);
  bool get adminProtected =>
      _profiles.firstWhere((profile) => profile.admin).protected;

  Future<void> verifyAdmin(String pin) => _queue(
    () => _checkPin(_profiles.firstWhere((profile) => profile.admin), pin),
  );

  Future<List<String>> eraseAll(Future<List<String>> Function() wipe) async {
    var leftover = const <String>[];
    await _queue(() async {
      _requireAdmin();
      leftover = await wipe();
      _erased = true;
      await preferences.clear();
    });
    return leftover;
  }

  bool allowsSource(String source) =>
      !locked &&
      SourceSite.isAvailable(source) &&
      profile.allows(source) &&
      sourceEnabled(source) &&
      !(adultLocked && SourceSite.isAdult(source));
  List<SourceSite> get sources =>
      SourceSite.values.where((site) => allowsSource(site.id)).toList();
  List<SourceSite> get permittedSources => [
    for (final site in SourceSite.values)
      if (!locked && profile.allows(site.id)) site,
  ];

  bool sourceEnabled(String source) => switch (_settings['sourceSwitches']) {
    final Map switches when switches[source] is bool =>
      switches[source] as bool,
    _ => true,
  };

  /// 成人（18+）片源锁是否开启（持久化）。
  /// 致敬码是否验证通过（首次启动需输入致敬码才可使用，通过后永久解锁）。
  bool get tributeUnlocked => _flag('tributeUnlocked', false);

  Future<void> setTributeUnlocked() => _setting('tributeUnlocked', true);

  /// 百宝袋普通视图解锁有效期：普通百宝袋码/含限制码解锁 30 天后需重新输入；
  /// 超级密码永久有效（baibaoUnlockedForever）；Token 登录态（baibaoTokenUnlocked）
  /// 随登录态存续，退出登录/Token 失效后回落到原本的基础档位。
  static const baibaoUnlockDuration = Duration(days: 30);

  bool _withinBaibaoWindow(Object? at) {
    if (at is! int) return false;
    final elapsed = DateTime.now().millisecondsSinceEpoch - at;
    return elapsed >= -60000 &&
        elapsed <= baibaoUnlockDuration.inMilliseconds;
  }

  /// 百宝袋普通视图是否已解锁（普通码/含限制码 30 天，超级码永久，Token 登录态有效）。
  bool get baibaoUnlocked {
    if (_flag('baibaoUnlockedForever', false)) return true;
    if (_flag('baibaoTokenUnlocked', false)) return true;
    if (_withinBaibaoWindow(_settings['baibaoFullUnlockedAt'])) return true;
    return _withinBaibaoWindow(_settings['baibaoUnlockedAt']);
  }

  /// 百宝袋是否解锁「含限制级模块」视图（含限制码 30 天，超级码永久，Token 登录态有效）。
  bool get baibaoFullUnlocked {
    if (_flag('baibaoUnlockedForever', false)) return true;
    if (_flag('baibaoTokenUnlocked', false)) return true;
    return _withinBaibaoWindow(_settings['baibaoFullUnlockedAt']);
  }

  /// 普通百宝袋码验证通过：只看普通模块，30 天内有效。
  Future<void> setBaibaoUnlocked() => _setting(
    'baibaoUnlockedAt',
    DateTime.now().millisecondsSinceEpoch,
  );

  /// 百宝袋含限制级码验证通过：普通+限制模块可见，30 天内有效。
  Future<void> setBaibaoFullUnlocked() => _setting(
    'baibaoFullUnlockedAt',
    DateTime.now().millisecondsSinceEpoch,
  );

  /// 是否处于超级密码永久解锁（不含 Token 登录态）。
  bool get baibaoUnlockedForever => _flag('baibaoUnlockedForever', false);

  /// 超级密码验证通过：永久解锁（含限制级），退出 Token 登录后仍保留。
  Future<void> setBaibaoUnlockedForever() =>
      _setting('baibaoUnlockedForever', true);

  /// 清除超级密码的永久解锁标记（用于旧数据迁移，不改动 30 天时间戳）。
  Future<void> clearBaibaoUnlockedForever() =>
      _setting('baibaoUnlockedForever', false);

  /// GitHub Token 登录态：验证通过的 Token 解锁含限制级，但不写基础档位；
  /// 退出登录或 Token 失效后清除，页面回落到进入 Token 前的普通/含限制/上锁状态。
  bool get baibaoTokenUnlocked => _flag('baibaoTokenUnlocked', false);

  Future<void> setBaibaoTokenUnlocked(bool value) =>
      _setting('baibaoTokenUnlocked', value);

  /// 百宝袋解锁模型版本：2 表示 Token 登录态与基础档位分离。
  bool get baibaoUnlockModelV2 => _settings['baibaoUnlockModel'] == 2;

  Future<void> markBaibaoUnlockModelV2() =>
      _setting('baibaoUnlockModel', 2);

  bool get adultLockEnabled => _flag('adultLockEnabled', false);

  /// 当前是否处于成人片源锁定态（开启且本会话尚未解锁）。
  bool get adultLocked => adultLockEnabled && !_adultUnlocked;

  /// 是否存在任何成人片源。
  bool get hasAdultSources => SourceSite.allValues.any((site) => site.adult);

  Future<void> setAdultLockEnabled(bool value) async {
    await _setting('adultLockEnabled', value);
    // 隐藏片源锁开启后，聚合搜索强制回到普通站源。
    if (value) await setAggregateAdult(false);
  }

  /// 本次会话内解锁成人片源（不持久化，重启后重新锁定）。
  void unlockAdult() {
    if (!_adultUnlocked) {
      _adultUnlocked = true;
      _notify();
    }
  }

  Future<void> setSourcesEnabled(Iterable<String> sources, bool enabled) {
    final ids = sources.where(validSourceId).toSet();
    if (ids.isEmpty) return Future.value();
    final epoch = _epoch;
    return _queue(() async {
      _requireAdmin();
      if (epoch != _epoch) throw StateError(tr('当前用户已变更，请重试'));
      final switches = _sanitizeSourceSwitches(_settings['sourceSwitches']);
      for (final id in ids) {
        switches[id] = enabled;
      }
      final settings = <String, Object?>{
        ..._settings,
        'sourceSwitches': switches,
      };
      if (!enabled) {
        // 批量关闭：把被关闭的源按当前相对顺序整体移到排序末尾并持久化，
        // 与单个关闭行为一致，重开后保持在沉底位置。
        final current = [for (final site in SourceSite.allValues) site.id];
        final order = [
          ...current.where((id) => !ids.contains(id)),
          ...current.where((id) => ids.contains(id)),
        ];
        settings['sourceOrder'] = order;
      }
      await _saveSettings(settings);
    });
  }

  Future<void> setSourceEnabled(String source, bool enabled) {
    if (!validSourceId(source) || !SourceSite.isAvailable(source)) {
      return Future.error(StateError(tr('站源无效')));
    }
    final epoch = _epoch;
    return _queue(() async {
      _requireAdmin();
      if (epoch != _epoch) throw StateError(tr('当前用户已变更，请重试'));
      final switches = _sanitizeSourceSwitches(_settings['sourceSwitches']);
      switches[source] = enabled;
      final settings = <String, Object?>{
        ..._settings,
        'sourceSwitches': switches,
      };
      if (!enabled) {
        // 关闭时把该源移到完整排序末尾并持久化：沉底位置固定下来，
        // 之后重新开启也不会跳回原位（开启不回写排序）。
        // 用 allValues 作基准而非 sourceOrder，确保未拖拽过的源也能正确沉底。
        final current = [for (final site in SourceSite.allValues) site.id];
        final order = current.where((id) => id != source).toList()..add(source);
        settings['sourceOrder'] = order;
      }
      await _saveSettings(settings);
    });
  }

  List<String> get sourceOrder =>
      _list(_settings['sourceOrder']).whereType<String>().toList();

  Future<void> setSourceOrder(List<String> order) {
    if (order.any((id) => !validSourceId(id))) {
      return Future.error(StateError(tr('站源无效')));
    }
    final epoch = _epoch;
    return _queue(() async {
      _requireAdmin();
      if (epoch != _epoch) throw StateError(tr('当前用户已变更，请重试'));
      final merged = {...order, ...sourceOrder}.take(100).toList();
      await _saveSettings({..._settings, 'sourceOrder': merged});
    });
  }

  List<String> _restoredModules = const [];

  List<String> takeRestoredModules() {
    final modules = _restoredModules;
    _restoredModules = const [];
    return modules;
  }

  Map<String, FollowCheck> get followChecks => Map.of(_followChecks);

  Future<void> saveFollowChecks(
    Map<String, FollowCheck> checks, {
    required int epoch,
  }) => _queue(() async {
    if (locked || epoch != _epoch) return;
    final kept = {
      for (final entry in checks.entries)
        if (_favorites.containsKey(entry.key)) entry.key: entry.value,
    };
    await _write(_userFile(_current, 'followChecks'), {
      for (final entry in kept.entries) entry.key: entry.value.toJson(),
    });
    _followChecks = kept;
  });

  List<WatchEntry> get history =>
      _history.values
          .where((entry) => allowsSource(entry.drama.source))
          // 过滤站源兜底产生的空壳剧：id 形如 "javdb:javdb"（sourceId 等于站源名），
          // 这类剧没有真实影片 ID，点进去详情/取流都会失败，还会霸占各分类的继续观看横幅。
          .where((entry) {
            final drama = entry.drama;
            final sid = drama.sourceId.isNotEmpty
                ? drama.sourceId
                : (drama.id.contains(':')
                    ? drama.id.split(':').last
                    : '');
            return sid.isNotEmpty && sid != drama.source;
          })
          .toList()
        ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
  List<Drama> get favorites => _favorites.values
      .where((drama) => allowsSource(drama.source))
      .toList()
      .reversed
      .toList();
  WatchEntry? watched(String id) {
    final entry = _history[id];
    return entry != null && allowsSource(entry.drama.source) ? entry : null;
  }

  bool isFavorite(String id) =>
      _favorites[id] != null && allowsSource(_favorites[id]!.source);
  FollowState? following(String id) =>
      isFavorite(id) ? _followStates[id] : null;

  /// 已收藏的演员，按最近收藏在前。过滤掉站源不可用/未开放/被禁用的条目。
  List<FavoriteActress> get favoriteActresses => _favoriteActresses.values
      .where((item) => allowsSource(item.source))
      .toList()
      .reversed
      .toList();

  bool isFavoriteActress(String key) {
    final item = _favoriteActresses[key];
    return item != null && allowsSource(item.source);
  }

  bool _flag(String key, bool fallback) => switch (_settings[key]) {
    final bool value => value,
    _ => fallback,
  };

  String get displayMode {
    final value = _settings['displayMode'];
    return _displayModes.contains(value) ? value as String : 'auto';
  }

  String get themeMode {
    final value = _settings['themeMode'];
    return _themeModes.contains(value) ? value as String : 'system';
  }

  String get language {
    final value = _settings['language'];
    return _languages.contains(value) ? value as String : 'zh';
  }

  bool get followSystemColor => _flag('followSystemColor', true);
  ThemeColor get themeColor =>
      ThemeColor.byName(_settings['themeColor']) ?? ThemeColor.star;
  bool get slidePages => _flag('slidePages', true);
  bool get sideBarExpanded => preferences.getBool('sideBarExpanded') ?? true;
  bool get playerWide => preferences.getBool('playerWide') ?? false;
  double get playerVolume => preferences.getDouble('playerVolume') ?? 100;
  ({double left, double top, double extent})? get miniWindow {
    final values = preferences
        .getString('miniWindow')
        ?.split(',')
        .map(double.tryParse)
        .toList();
    if (values == null || values.length != 3 || values.contains(null)) {
      return null;
    }
    return (left: values[0]!, top: values[1]!, extent: values[2]!);
  }

  bool get televisionKeyboard => _flag('televisionKeyboard', false);
  String get startupTab {
    final value = _settings['startupTab'];
    if (!_startupTabs.contains(value)) return 'explore';
    // 推荐入口已关闭时「推荐」不是可达页面（底部胶囊不显示该标签），
    // 统一兜底为首页，避免出现选了推荐却只能进首页的无效状态。
    if (value == 'recommend' && !showRecommendTab) return 'explore';
    return value as String;
  }

  /// 推荐沉浸刷剧首屏预热模式：off（默认）/auto（代理开才预热）/on（总是预热）。
  String get feedPreheat {
    final value = _settings['feedPreheat'];
    return _feedPreheatModes.contains(value) ? value as String : 'off';
  }

  /// B1 预热强度：light（默认，仅元数据）/medium（含首集播放地址）/deep（完整含拉流）。
  String get feedPreheatDepth {
    final value = _settings['feedPreheatDepth'];
    return _feedPreheatDepths.contains(value) ? value as String : 'light';
  }

  /// 代理连通性检测的目标地址（用户填写，用于通过代理访问以测速/判活）。
  /// 仅保存在本机，不写入备份。空字符串表示未设置。
  String get proxyPingTarget {
    final value = _settings['proxyPingTarget'];
    // 从未写过该配置（新安装）时用默认检测地址；主动清空（空串）则尊重用户的清空。
    return value is String ? value.trim() : defaultProxyPingTarget;
  }

  Future<void> setProxyPingTarget(String value) =>
      _setting('proxyPingTarget', value.trim());

  /// 已保存的代理地址，最近添加的排在最前面。仅保存在本机，不写入备份。
  List<String> get savedProxies =>
      _list(_settings['savedProxies']).whereType<String>().toList();

  /// 添加一个代理地址到已存列表最前面（去重，避免重复保存同一地址）。
  Future<void> addSavedProxy(String value) {
    final address = value.trim();
    if (address.isEmpty) return Future.value();
    return _setting('savedProxies', [
      address,
      ...savedProxies.where((item) => item != address),
    ]);
  }

  /// 从已存代理列表移除指定地址。
  Future<void> removeSavedProxy(String value) => _setting(
    'savedProxies',
    savedProxies.where((item) => item != value).toList(),
  );

  /// 就地编辑一条已存代理地址：把 [oldValue] 替换为 [newValue]，保持它在列表中的位置。
  ///
  /// 与 [addSavedProxy] 不同，这里不会新增条目——用于「选中某条已存地址后修改输入框再保存」
  /// 的场景，语义是编辑该条而非另存一条。若新地址与列表中其他条目重复，先去重再插入，
  /// 保证列表里始终只有一份 [newValue]。[oldValue] 不在列表中时不改动。
  Future<void> replaceSavedProxy(String oldValue, String newValue) {
    final old = oldValue.trim();
    final next = newValue.trim();
    if (old.isEmpty || next.isEmpty || old == next) return Future.value();
    final current = savedProxies;
    if (!current.contains(old)) return Future.value();
    final replaced = current.map((item) => item == old ? next : item).toList();
    // old -> next 后可能与已有条目重复，去重时保留先前出现的位置。
    final deduped = <String>[];
    for (final item in replaced) {
      if (!deduped.contains(item)) deduped.add(item);
    }
    return _setting('savedProxies', deduped);
  }

  /// 最近一次代理连通性检测结果（内存态，不持久化）。
  ProxyPingResult? _proxyPingResult;
  ProxyPingResult? get proxyPingResult => _proxyPingResult;
  bool get proxyPinging => _proxyPingChecking;
  bool _proxyPingChecking = false;
  /// 最近一次发起 ping 的时刻，用于回前台时节流判断是否值得重测。
  DateTime? _lastProxyPingRequest;

  /// 通过 [proxyUrl] 代理访问用户填写的检测目标，更新结果并通知监听者。
  /// 并发调用以最后一次为准，避免「我的」页与代理设置页重复触发时相互覆盖。
  Future<void> refreshProxyPing(String proxyUrl) async {
    final target = proxyPingTarget;
    _lastProxyPingRequest = DateTime.now();
    final epoch = ++_proxyPingEpoch;
    if (target.isEmpty || proxyUrl.isEmpty) {
      _proxyPingResult = null;
      _proxyPingChecking = false;
      _notify();
      return;
    }
    _proxyPingChecking = true;
    _notify();
    final result = await pingThroughProxy(proxyUrl: proxyUrl, target: target);
    if (epoch != _proxyPingEpoch || _disposed) return;
    _proxyPingResult = result;
    _proxyPingChecking = false;
    _notify();
  }

  int _proxyPingEpoch = 0;

  /// 单模块手动代理的连通性检测结果（内存态，不持久化）。
  /// 与全局代理结果分开保存：全局结果供「我的」代理开关与代理地址设置页使用，
  /// 单模块结果只供单模块手动代理弹窗使用，避免两者互相覆盖对方的 ping 速度。
  ProxyPingResult? _sourceProxyPingResult;
  ProxyPingResult? get sourceProxyPingResult => _sourceProxyPingResult;
  bool get sourceProxyPinging => _sourceProxyPingChecking;
  bool _sourceProxyPingChecking = false;

  /// 通过 [proxyUrl]（单模块手动代理选中的地址）访问检测目标，
  /// 只更新单模块代理的 ping 状态，不影响「我的」代理开关显示的全局结果。
  Future<void> refreshSourceProxyPing(String proxyUrl) async {
    final target = proxyPingTarget;
    final epoch = ++_sourceProxyPingEpoch;
    if (target.isEmpty || proxyUrl.isEmpty) {
      _sourceProxyPingResult = null;
      _sourceProxyPingChecking = false;
      _notify();
      return;
    }
    _sourceProxyPingChecking = true;
    _notify();
    final result = await pingThroughProxy(proxyUrl: proxyUrl, target: target);
    if (epoch != _sourceProxyPingEpoch || _disposed) return;
    _sourceProxyPingResult = result;
    _sourceProxyPingChecking = false;
    _notify();
  }

  int _sourceProxyPingEpoch = 0;

  /// 每次进入/点击「我的」页自增，供代理开关据此重新 ping。
  final ValueNotifier<int> mineTabTick = ValueNotifier(0);

  void noteMineTabOpened() => mineTabTick.value++;

  /// 网络可能发生变化（App 回到前台）时作废上次连通性结果。
  ///
  /// 旧结果（如家里 WiFi 下测出的「已连接 404ms」）在网络切换后不再可信；
  /// 先清空以免继续展示假连接，再由调用方触发一次真实重测。带 [minInterval]
  /// 节流，避免频繁进出后台反复作废。返回是否实际作废。
  bool invalidateProxyPingOnNetworkChange({
    Duration minInterval = const Duration(seconds: 20),
  }) {
    final now = DateTime.now();
    final last = _lastProxyPingRequest;
    if (last != null && now.difference(last) < minInterval) return false;
    // 递增 epoch 让仍在飞行中的旧 ping 结果作废，不会覆盖新状态。
    _proxyPingEpoch++;
    _proxyPingResult = null;
    _proxyPingChecking = false;
    _notify();
    return true;
  }

  bool get historyTab => _flag('historyTab', true);

  /// 是否在底部胶囊显示「推荐」入口（外观 → 显示推荐入口）。
  bool get showRecommendTab => _flag('showRecommendTab', true);

  /// 推荐沉浸式刷剧流上次选择的站源；与常规播放器的 source 分开存储，
  /// 避免刷剧流切源影响首页/搜索/详情的默认站源。
  String get recommendSource {
    final value = _settings['recommendSource'];
    return value is String && value.isNotEmpty ? value : '';
  }

  /// 演员头像外部资料源密钥。仅保存在本机，不写入备份/账号同步白名单。
  String get tmdbApiKey {
    final value = _settings['tmdbApiKey'];
    return value is String ? value : '';
  }

  Future<void> setTmdbApiKey(String value) =>
      _setting('tmdbApiKey', value.trim());

  String get thePornDbToken {
    final value = _settings['thePornDbToken'];
    return value is String ? value : '';
  }

  Future<void> setThePornDbToken(String value) =>
      _setting('thePornDbToken', value.trim());

  /// 演员头像外部回退开关。默认开启：站源头像缺失或加载失败时自动回退外部源，
  /// 让演员头像尽量有图可显示。用户手动关闭后保持关闭。
  bool get actorAvatarFallback => _flag('actorAvatarFallback', true);
  Future<void> setActorAvatarFallback(bool value) =>
      _setting('actorAvatarFallback', value);

  /// 用户手动纠正的演员别名映射（原名 → 规范名），仅存本机。
  Map<String, String> get actorAliasOverrides => _map(
    _settings['actorAliasOverrides'],
  ).map((key, value) => MapEntry(key.toString(), value.toString()));

  Future<void> setActorAliasOverride(String original, String canonical) async {
    final overrides = {...actorAliasOverrides};
    if (canonical.trim().isEmpty) {
      overrides.remove(original);
    } else {
      overrides[original] = canonical.trim();
    }
    await _setting('actorAliasOverrides', overrides);
  }

  /// 聚合搜索：一次搜索所有可用站源并汇总结果。
  bool get aggregateSearch => _flag('aggregateSearch', false);

  /// 聚合搜索 18+ 开关：关=只搜普通站源，开=只搜 18+ 站源。
  bool get aggregateAdult => _flag('aggregateAdult', false);

  /// 播放器分发：默认播放器 / 编码档位 / 自定义模板。
  String get defaultPlayerKind =>
      _settings['defaultPlayerKind'] as String? ?? 'builtin';
  Future<void> setDefaultPlayerKind(String value) =>
      _setting('defaultPlayerKind', value);
  String get playerEncodingMode =>
      _settings['playerEncodingMode'] as String? ?? 'auto';
  Future<void> setPlayerEncodingMode(String value) =>
      _setting('playerEncodingMode', value);
  String get customPlayerTemplate =>
      _settings['customPlayerTemplate'] as String? ??
      'myplayer://play?url={url}';
  Future<void> setCustomPlayerTemplate(String value) =>
      _setting('customPlayerTemplate', value);

  bool get exploreBanner => _flag('exploreBanner', true);
  bool get pureBlack => _flag('pureBlack', false);
  bool get blurCoversButton => _flag('blurCoversButton', true);
  String get blurCoversLaunch => switch (_settings['blurCoversLaunch']) {
    final String mode when coverBlurLaunchModes.containsKey(mode) => mode,
    _ => switch (_settings['blurCoversOnLaunch']) {
      true => 'all',
      false => 'off',
      _ => 'adult',
    },
  };
  bool get blurAllCovers => _flag('blurAllCovers', true);
  bool get checkUpdates => _flag('checkUpdates', true);
  bool get autoExport => _flag('exportAfterDownload', false);
  bool get deleteAfterAutoExport => _flag('deleteAfterAutoExport', false);
  bool get deleteAfterManualExport => _flag('deleteAfterManualExport', false);
  bool get shareUsage => _flag('shareUsage', true);
  int get acceptedTerms => switch (_settings['acceptedTerms']) {
    final int version => version,
    _ => 0,
  };
  String get ignoredUpdate => switch (_settings['ignoredUpdate']) {
    final String version => version,
    _ => '',
  };

  String get source {
    if (locked) return '';
    final value = _userSettings['source'];
    return sources.any((site) => site.id == value)
        ? value as String
        : sources.firstOrNull?.id ?? '';
  }

  DownloadPreferences get downloadPreferences {
    if (locked) return const DownloadPreferences();
    try {
      return DownloadPreferences.fromJson(
        Map<String, dynamic>.from(_userSettings['downloadPreferences'] as Map),
      );
    } catch (_) {
      return const DownloadPreferences();
    }
  }

  PlaybackPreferences get playbackPreferences {
    if (locked) return const PlaybackPreferences();
    try {
      return PlaybackPreferences.fromJson(
        Map<String, dynamic>.from(_userSettings['playback'] as Map),
      );
    } catch (_) {
      return const PlaybackPreferences();
    }
  }

  List<String> get recentSearches {
    if (locked) return const [];
    return _list(
      _userSettings['recentSearches'],
    ).whereType<String>().take(webDavMaxRecentSearches).toList();
  }

  Future<void> _saveSettings(Map<String, Object?> settings) async {
    await _write(_settingsFile, settings);
    _settings = settings;
    SourceSite.arrange(sourceOrder);
    _notify();
  }

  Future<void> _setting(String key, Object value) =>
      _queue(() => _saveSettings({..._settings, key: value}));

  Future<void> _userSetting(String key, Object value) {
    final epoch = _epoch;
    return _queue(() async {
      if (locked || epoch != _epoch) throw StateError(tr('当前用户已变更，请重试'));
      final settings = {..._userSettings, key: value};
      await _write(_userFile(_current, 'settings'), settings);
      _userSettings = settings;
      _notify();
    });
  }

  Future<void> rememberSearch(String text) {
    final query = text.trim();
    if (query.isEmpty || query.runes.length > webDavMaxSearchRunes) {
      return Future.value();
    }
    final epoch = _epoch;
    return _queue(() async {
      if (locked || epoch != _epoch) return;
      final key = recentSearchKey(query);
      final entries = [
        query,
        ...recentSearches.where((entry) => recentSearchKey(entry) != key),
      ].take(webDavMaxRecentSearches).toList();
      final settings = {..._userSettings, 'recentSearches': entries};
      await _write(_userFile(_current, 'settings'), settings);
      _userSettings = settings;
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      final maxUpdated = _syncMeta.searchUpdatedAt.values.fold(
        _syncMeta.searchClearedAt,
        (prev, value) => value > prev ? value : prev,
      );
      final updatedAt = nowMs > maxUpdated ? nowMs : maxUpdated + 1;
      final searchUpdated = Map<String, int>.of(_syncMeta.searchUpdatedAt);
      final searchDeleted = Map<String, int>.of(_syncMeta.searchDeletedAt);
      searchUpdated[key] = updatedAt;
      searchDeleted.remove(key);
      await _saveSyncMeta(
        _syncMeta.copyWith(
          searchUpdatedAt: searchUpdated,
          searchDeletedAt: searchDeleted,
        ),
      );
      _notify();
      _notifySync(immediate: true);
    });
  }

  Future<void> clearRecentSearches() {
    final epoch = _epoch;
    return _queue(() async {
      if (locked || epoch != _epoch) throw StateError(tr('当前用户已变更，请重试'));
      final settings = {..._userSettings, 'recentSearches': const <String>[]};
      await _write(_userFile(_current, 'settings'), settings);
      _userSettings = settings;
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      final maxExisting = _syncMeta.searchUpdatedAt.values.fold(
        _syncMeta.searchClearedAt,
        (prev, value) => value > prev ? value : prev,
      );
      final clearedAt = nowMs > maxExisting ? nowMs : maxExisting + 1;
      await _saveSyncMeta(
        _syncMeta.copyWith(
          searchUpdatedAt: const {},
          searchDeletedAt: const {},
          searchClearedAt: clearedAt,
        ),
      );
      _notify();
      _notifySync(immediate: true);
    });
  }

  Future<void> forgetSearch(String query) {
    final epoch = _epoch;
    return _queue(() async {
      if (locked || epoch != _epoch) throw StateError(tr('当前用户已变更，请重试'));
      final current = recentSearches;
      final entries = [
        for (final entry in current)
          if (entry != query) entry,
      ];
      if (entries.length == current.length) return;
      final settings = {..._userSettings, 'recentSearches': entries};
      await _write(_userFile(_current, 'settings'), settings);
      _userSettings = settings;
      final trimmed = query.trim();
      if (trimmed.isNotEmpty) {
        final key = recentSearchKey(trimmed);
        final nowMs = DateTime.now().millisecondsSinceEpoch;
        final searchUpdated = Map<String, int>.of(_syncMeta.searchUpdatedAt);
        final searchDeleted = Map<String, int>.of(_syncMeta.searchDeletedAt);
        final prevAt = searchUpdated.remove(key) ?? 0;
        searchDeleted[key] = nowMs > prevAt ? nowMs : prevAt + 1;
        await _saveSyncMeta(
          _syncMeta.copyWith(
            searchUpdatedAt: searchUpdated,
            searchDeletedAt: searchDeleted,
          ),
        );
      }
      _notify();
      _notifySync(immediate: true);
    });
  }

  Future<void> setForceLogin(bool value) => _queue(() async {
    _requireAdmin();
    await _saveUsers(_profiles, _current, value);
    _forceLogin = value;
    _notify();
  });

  Future<void> setSource(String value) {
    if (!allowsSource(value)) {
      return Future.error(StateError(tr('当前用户没有此站源权限')));
    }
    return _userSetting('source', value);
  }

  Future<void> setDisplayMode(String value) => _displayModes.contains(value)
      ? _setting('displayMode', value)
      : Future.value();
  Future<void> setThemeMode(String value) => _themeModes.contains(value)
      ? _setting('themeMode', value)
      : Future.value();
  Future<void> setLanguage(String value) =>
      _languages.contains(value) ? _setting('language', value) : Future.value();
  Future<void> setFollowSystemColor(bool value) =>
      _setting('followSystemColor', value);
  Future<void> setThemeColor(ThemeColor value) =>
      _setting('themeColor', value.name);
  Future<void> setSideBarExpanded(bool value) => _queue(() async {
    await preferences.setBool('sideBarExpanded', value);
    _notify();
  });
  Future<void> setPlayerWide(bool value) => _queue(() async {
    await preferences.setBool('playerWide', value);
    _notify();
  });
  Future<void> setPlayerVolume(double value) =>
      _queue(() => preferences.setDouble('playerVolume', value));
  Future<void> setMiniWindow(
    ({double left, double top, double extent}) value,
  ) => _queue(
    () => preferences.setString(
      'miniWindow',
      '${value.left},${value.top},${value.extent}',
    ),
  );
  Future<void> setTelevisionKeyboard(bool value) =>
      _setting('televisionKeyboard', value);
  Future<void> setStartupTab(String value) => _setting('startupTab', value);
  Future<void> setFeedPreheat(String value) =>
      _feedPreheatModes.contains(value)
          ? _setting('feedPreheat', value)
          : Future.value();
  Future<void> setFeedPreheatDepth(String value) =>
      _feedPreheatDepths.contains(value)
          ? _setting('feedPreheatDepth', value)
          : Future.value();
  Future<void> setHistoryTab(bool value) => _setting('historyTab', value);
  Future<void> setShowRecommendTab(bool value) {
    // 关闭推荐入口时，如果启动页当前设为「推荐」，同步改回首页并一次写入，
    // 避免留下指向已隐藏标签的启动页配置。
    if (!value && _settings['startupTab'] == 'recommend') {
      return _queue(
        () => _saveSettings({
          ..._settings,
          'showRecommendTab': false,
          'startupTab': 'explore',
        }),
      );
    }
    return _setting('showRecommendTab', value);
  }
  Future<void> setRecommendSource(String value) =>
      _setting('recommendSource', value);
  Future<void> setAggregateSearch(bool value) =>
      _setting('aggregateSearch', value);
  Future<void> setAggregateAdult(bool value) =>
      _setting('aggregateAdult', value);
  Future<void> setExploreBanner(bool value) => _setting('exploreBanner', value);
  Future<void> setSlidePages(bool value) => _setting('slidePages', value);
  Future<void> setPureBlack(bool value) => _setting('pureBlack', value);
  Future<void> setBlurCoversButton(bool value) =>
      _setting('blurCoversButton', value);
  Future<void> setBlurCoversLaunch(String value) =>
      coverBlurLaunchModes.containsKey(value)
      ? _setting('blurCoversLaunch', value)
      : Future.value();
  Future<void> setBlurAllCovers(bool value) => _setting('blurAllCovers', value);
  Future<void> setCheckUpdates(bool value) => _setting('checkUpdates', value);
  Future<void> setAutoExport(bool value) =>
      _setting('exportAfterDownload', value);
  Future<void> setDeleteAfterAutoExport(bool value) =>
      _setting('deleteAfterAutoExport', value);
  Future<void> setDeleteAfterManualExport(bool value) =>
      _setting('deleteAfterManualExport', value);
  Future<void> setShareUsage(bool value) => _setting('shareUsage', value);
  Future<void> setAcceptedTerms(int version) =>
      _setting('acceptedTerms', version);
  Future<void> setIgnoredUpdate(String version) =>
      _setting('ignoredUpdate', version);
  Future<void> setPlaybackPreferences(PlaybackPreferences value) {
    PlaybackPreferences.fromJson(value.toJson());
    return _userSetting('playback', value.toJson());
  }

  Future<void> setDownloadPreferences(DownloadPreferences value) {
    DownloadPreferences.fromJson(value.toJson());
    return _userSetting('downloadPreferences', value.toJson());
  }

  Future<void> _saveStates(Map<String, FollowState> states) async {
    await _write(_userFile(_current, 'followStates'), {
      for (final entry in states.entries) entry.key: entry.value.toJson(),
    });
    _followStates
      ..clear()
      ..addAll(states);
  }

  Future<void> _saveFavorites(Map<String, Drama> favorites) async {
    await _write(_userFile(_current, 'favorites'), [
      for (final drama in favorites.values) drama.toJson(),
    ]);
    _favorites
      ..clear()
      ..addAll(favorites);
  }

  Future<void> _saveFavoriteActresses(
    Map<String, FavoriteActress> actresses,
  ) async {
    await _write(_userFile(_current, 'favoriteActresses'), [
      for (final actress in actresses.values) actress.toJson(),
    ]);
    _favoriteActresses
      ..clear()
      ..addAll(actresses);
  }

  /// 批量取消收藏演员（编辑模式）。
  Future<void> removeFavoriteActresses(Set<String> keys) {
    if (keys.isEmpty) return Future.value();
    final epoch = _epoch;
    return _queue(() async {
      if (locked || epoch != _epoch) return;
      final entries = Map.of(_favoriteActresses);
      final removed = keys.where(entries.containsKey).toList();
      if (removed.isEmpty) return;
      entries.removeWhere((key, _) => keys.contains(key));
      await _saveFavoriteActresses(entries);
      _notify();
    });
  }

  /// 收藏 / 取消收藏演员。[source] 为真实站源 id，用于限制级过滤。
  Future<void> toggleFavoriteActress(Actress actress, String source) {
    final epoch = _epoch;
    return _queue(() async {
      if (locked || epoch != _epoch) return;
      if (actress.id.isEmpty || actress.sourceId.isEmpty) return;
      if (!allowsSource(source)) return;
      final entries = Map.of(_favoriteActresses);
      final key = actress.key;
      if (entries.containsKey(key)) {
        entries.remove(key);
      } else {
        if (entries.length >= 20000) {
          throw StateError(tr('追演员数量已达上限，请先整理'));
        }
        entries[key] = FavoriteActress(actress: actress, source: source);
      }
      await _saveFavoriteActresses(entries);
      _notify();
    });
  }

  Future<void> _saveHistory(Iterable<WatchEntry> entries) async {
    final rows = entries.toList();
    await _write(_userFile(_current, 'history'), [
      for (final entry in rows) entry.toJson(),
    ]);
    _history
      ..clear()
      ..addEntries(rows.map((entry) => MapEntry(entry.drama.id, entry)));
  }

  Set<String> get _activeSearchKeys => {
    for (final entry in recentSearches)
      if (entry.trim().isNotEmpty) recentSearchKey(entry),
  };

  Future<void> _saveSyncMeta(SyncMeta meta) async {
    final pruned = meta.prune(
      activeFavoriteIds: _favorites.keys.toSet(),
      activeSearchKeys: _activeSearchKeys,
    );
    await _write(_userFile(_current, 'syncMeta'), pruned.toJson());
    _syncMeta = pruned;
  }

  Future<void> toggleFavorite(Drama drama) {
    final epoch = _epoch;
    return _queue(() async {
      if (!allowsSource(drama.source) || epoch != _epoch) return;
      final entries = Map.of(_favorites);
      final states = Map.of(_followStates);
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      final favUpdated = Map<String, int>.of(_syncMeta.favoriteUpdatedAt);
      final favDeleted = Map<String, int>.of(_syncMeta.favoriteDeletedAt);
      if (entries.containsKey(drama.id)) {
        entries.remove(drama.id);
        states.remove(drama.id);
        favUpdated.remove(drama.id);
        favDeleted[drama.id] = nowMs;
      } else {
        if (entries.length >= 20000) throw StateError(tr('追剧数量已达上限，请先整理追剧'));
        entries[drama.id] = drama;
        states[drama.id] = FollowState.initial(drama);
        favUpdated[drama.id] = nowMs;
        favDeleted.remove(drama.id);
        for (final entry in states.entries.toList()) {
          if (entry.key == drama.id) continue;
          final pruned = entry.value.removeSeriesSeason(drama.id);
          if (!identical(pruned, entry.value)) states[entry.key] = pruned;
        }
      }
      await _saveStates(states);
      await _saveFavorites(entries);
      await _saveSyncMeta(
        _syncMeta.copyWith(
          favoriteUpdatedAt: favUpdated,
          favoriteDeletedAt: favDeleted,
        ),
      );
      _notify();
      _notifySync(immediate: true);
    });
  }

  Future<Set<String>> profilesFollowing(String dramaId) async {
    await _writes.catchError((Object _) {});
    _requireAdmin();
    final followed = <String>{};
    for (final profile in _profiles) {
      if (profile.admin) continue;
      for (final row in _rows(
        await _readFile(_userFile(profile.id, 'favorites')),
      )) {
        try {
          if (Drama.fromJson(row).id == dramaId) {
            followed.add(profile.id);
            break;
          }
        } catch (_) {}
      }
    }
    return followed;
  }

  Future<void> setFavoriteForProfile(
    String profileId,
    Drama drama, {
    required bool following,
  }) => _queue(() async {
    _requireAdmin();
    final target = _profiles
        .where((profile) => !profile.admin && profile.id == profileId)
        .firstOrNull;
    if (target == null) throw StateError(tr('用户不存在'));
    if (following &&
        (!SourceSite.isAvailable(drama.source) ||
            !sourceEnabled(drama.source) ||
            !target.allows(drama.source))) {
      throw StateError(tr('该用户未开放此站源'));
    }
    final entries = <String, Drama>{};
    for (final row in _rows(
      await _readFile(_userFile(target.id, 'favorites')),
    )) {
      try {
        final item = Drama.fromJson(row);
        entries[item.id] = item;
      } catch (_) {}
    }
    final rawStates = _map(
      await _readFile(_userFile(target.id, 'followStates')),
    );
    final states = <String, FollowState>{};
    for (final item in entries.values) {
      try {
        states[item.id] = FollowState.fromJson(
          Map<String, dynamic>.from(rawStates[item.id] as Map),
        );
      } catch (_) {
        states[item.id] = FollowState.initial(item);
      }
    }
    SyncMeta meta;
    try {
      meta = SyncMeta.fromJson(
        await _readFile(_userFile(target.id, 'syncMeta')),
      );
    } catch (_) {
      meta = const SyncMeta();
    }
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final favUpdated = Map<String, int>.of(meta.favoriteUpdatedAt);
    final favDeleted = Map<String, int>.of(meta.favoriteDeletedAt);
    if (following) {
      if (!entries.containsKey(drama.id) && entries.length >= 20000) {
        throw StateError(tr('追剧数量已达上限，请先整理追剧'));
      }
      entries[drama.id] = drama;
      states.putIfAbsent(drama.id, () => FollowState.initial(drama));
      favUpdated[drama.id] = nowMs;
      favDeleted.remove(drama.id);
      for (final entry in states.entries.toList()) {
        if (entry.key == drama.id) continue;
        final pruned = entry.value.removeSeriesSeason(drama.id);
        if (!identical(pruned, entry.value)) states[entry.key] = pruned;
      }
    } else {
      entries.remove(drama.id);
      states.remove(drama.id);
      favUpdated.remove(drama.id);
      favDeleted[drama.id] = nowMs;
    }
    final pruned = meta
        .copyWith(favoriteUpdatedAt: favUpdated, favoriteDeletedAt: favDeleted)
        .prune(activeFavoriteIds: entries.keys.toSet());
    await _write(_userFile(target.id, 'followStates'), {
      for (final entry in states.entries) entry.key: entry.value.toJson(),
    });
    await _write(_userFile(target.id, 'favorites'), [
      for (final item in entries.values) item.toJson(),
    ]);
    await _write(_userFile(target.id, 'syncMeta'), pruned.toJson());
  });

  Future<void> removeFavorites(Set<String> ids) {
    final epoch = _epoch;
    return _queue(() async {
      if (epoch != _epoch) return;
      final removed = {
        for (final id in ids)
          if (_favorites[id] case final drama? when allowsSource(drama.source))
            id,
      };
      if (removed.isEmpty) return;
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      final favUpdated = Map<String, int>.of(_syncMeta.favoriteUpdatedAt)
        ..removeWhere((id, _) => removed.contains(id));
      final favDeleted = Map<String, int>.of(_syncMeta.favoriteDeletedAt);
      for (final id in removed) {
        favDeleted[id] = nowMs;
      }
      await _saveStates(
        Map.of(_followStates)..removeWhere((id, _) => removed.contains(id)),
      );
      await _saveFavorites(
        Map.of(_favorites)..removeWhere((id, _) => removed.contains(id)),
      );
      await _saveSyncMeta(
        _syncMeta.copyWith(
          favoriteUpdatedAt: favUpdated,
          favoriteDeletedAt: favDeleted,
        ),
      );
      _notify();
      _notifySync(immediate: true);
    });
  }

  Future<void> markUpdatesRead(String id) {
    final epoch = _epoch;
    return _queue(() async {
      if (!isFavorite(id) || epoch != _epoch) return;
      await _saveStates(
        Map.of(_followStates)..[id] = _followStates[id]!.markRead(),
      );
      _notify();
      _notifySync(immediate: true);
    });
  }

  Future<void> observeFollowSeasons(
    String id,
    List<DramaSeason> seasons, {
    bool? baseline,
  }) => observeFollowSeasonsBatch({id: seasons}, baseline: baseline);

  Future<void> observeFollowSeasonsBatch(
    Map<String, List<DramaSeason>> batches, {
    bool? baseline,
  }) {
    final epoch = _epoch;
    final copied = Map<String, List<DramaSeason>>.of(batches);
    return _queue(() async {
      if (locked || epoch != _epoch) return;
      final states = Map.of(_followStates);
      final favoriteIds = _favorites.keys.toSet();
      final watchedIds = _history.keys.toSet();
      var changed = false;
      for (final entry in copied.entries) {
        final favorite = _favorites[entry.key];
        final current = states[entry.key];
        if (favorite == null ||
            current == null ||
            !allowsSource(favorite.source)) {
          continue;
        }
        final updated = current.observeSeasons(
          anchorId: entry.key,
          seasons: entry.value,
          favoriteIds: favoriteIds,
          watchedIds: watchedIds,
          baseline: baseline,
        );
        if (!identical(updated, current)) {
          states[entry.key] = updated;
          changed = true;
        }
      }
      if (!changed) return;
      await _saveStates(states);
      _notify();
      _notifySync(immediate: false);
    });
  }

  Future<void> saveWatch(WatchEntry entry, {bool quiet = false}) {
    final epoch = _epoch;
    return _queue(() async {
      if (!allowsSource(entry.drama.source) || epoch != _epoch) return;
      final id = entry.drama.id;
      final latest = _history.values.firstOrNull;
      final previous = _history[id]?.drama;
      final current = previous == null
          ? entry
          : WatchEntry(
              drama: previous.merge(entry.drama),
              episode: entry.episode,
              position: entry.position,
              duration: entry.duration,
              updatedAt: entry.updatedAt,
            );
      final sorted = [
        for (final other in _history.values)
          if (other.drama.id != id) other,
        current,
      ]..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
      await _saveHistory(sorted.take(300));
      if (_syncMeta.historyDeletedAt.containsKey(id)) {
        final historyDeleted = Map<String, int>.of(_syncMeta.historyDeletedAt)
          ..remove(id);
        await _saveSyncMeta(
          _syncMeta.copyWith(historyDeletedAt: historyDeleted),
        );
      }
      var changed =
          !quiet ||
          latest == null ||
          latest.drama.id != id ||
          latest.episode != current.episode ||
          jsonEncode(latest.drama) != jsonEncode(current.drama);
      var states = _followStates;
      if (states[id] case final following?) {
        final state = following.observe(current.drama);
        if (jsonEncode(state) != jsonEncode(following)) {
          states = Map.of(states)..[id] = state;
        }
        final favorite = _favorites[id]!;
        final merged = favorite.merge(current.drama);
        if (jsonEncode(merged) != jsonEncode(favorite)) {
          await _saveFavorites(Map.of(_favorites)..[id] = merged);
          changed = true;
        }
      }
      for (final item in states.entries.toList()) {
        if (item.key == id) continue;
        final marked = item.value.markSeriesSeasonRead(id);
        if (!identical(marked, item.value)) {
          if (identical(states, _followStates)) states = Map.of(states);
          states[item.key] = marked;
        }
      }
      if (!identical(states, _followStates)) {
        await _saveStates(states);
        changed = true;
      }
      if (changed) _notify();
      _notifySync(immediate: !quiet);
    });
  }

  Future<void> clearHistory() {
    final epoch = _epoch;
    return _queue(() async {
      if (locked || epoch != _epoch) return;
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      final clearedAt = nowMs > _syncMeta.historyClearedAt
          ? nowMs
          : _syncMeta.historyClearedAt;
      await _saveHistory(const []);
      await _saveSyncMeta(
        _syncMeta.copyWith(
          historyClearedAt: clearedAt,
          historyDeletedAt: const {},
        ),
      );
      _notify();
      _notifySync(immediate: true);
    });
  }

  Future<void> removeHistory(Set<String> ids) {
    final epoch = _epoch;
    return _queue(() async {
      if (epoch != _epoch) return;
      final removed = {
        for (final id in ids)
          if (_history[id] case final entry?
              when allowsSource(entry.drama.source))
            id,
      };
      if (removed.isEmpty) return;
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      final historyDeleted = Map<String, int>.of(_syncMeta.historyDeletedAt);
      for (final id in removed) {
        historyDeleted[id] = nowMs;
      }
      await _saveHistory(
        _history.values.where((entry) => !removed.contains(entry.drama.id)),
      );
      await _saveSyncMeta(_syncMeta.copyWith(historyDeletedAt: historyDeleted));
      _notify();
      _notifySync(immediate: true);
    });
  }

  Future<void> refreshDrama(Drama drama) => refreshDramas([drama]);

  Future<void> refreshDramas(Iterable<Drama> dramas) {
    final epoch = _epoch;
    final updates = dramas.toList();
    return _queue(() async {
      if (locked || epoch != _epoch) return;
      final favorites = Map.of(_favorites);
      final history = Map.of(_history);
      final states = Map.of(_followStates);
      var favoritesChanged = false, historyChanged = false;
      for (final drama in updates) {
        if (!allowsSource(drama.source)) continue;
        if (favorites[drama.id] case final favorite?) {
          final merged = favorite.merge(drama);
          if (jsonEncode(merged) != jsonEncode(favorite)) {
            favorites[drama.id] = merged;
            favoritesChanged = true;
          }
          states[drama.id] = states[drama.id]!.observe(merged);
        }
        if (history[drama.id] case final watched?) {
          final merged = watched.drama.merge(drama);
          if (jsonEncode(merged) != jsonEncode(watched.drama)) {
            history[drama.id] = WatchEntry(
              drama: merged,
              episode: watched.episode,
              position: watched.position,
              duration: watched.duration,
              updatedAt: watched.updatedAt,
            );
            historyChanged = true;
          }
        }
      }
      final statesChanged = jsonEncode(states) != jsonEncode(_followStates);
      if (!favoritesChanged && !historyChanged && !statesChanged) return;
      if (statesChanged) await _saveStates(states);
      if (favoritesChanged) await _saveFavorites(favorites);
      if (historyChanged) await _saveHistory(history.values);
      _notify();
      _notifySync(immediate: false);
    });
  }

  Future<SyncSnapshot> exportSyncSnapshot() async {
    await _writes.catchError((Object _) {});
    if (locked) throw StateError(tr('当前用户已锁定，无法同步'));
    final history = _history.values.toList()
      ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    return SyncSnapshot(
      history: history,
      favorites: _favorites.values.toList(),
      followStates: Map<String, FollowState>.of(_followStates),
      recentSearches: recentSearches,
      meta: _syncMeta,
      updatedAt: DateTime.now(),
    );
  }

  Future<bool> applySyncSnapshot(
    SyncSnapshot snapshot, {
    required int epoch,
  }) async {
    var applied = false;
    await _queue(() async {
      if (locked || epoch != _epoch) return;
      final favorites = {
        for (final drama in snapshot.favorites) drama.id: drama,
      };
      final states = <String, FollowState>{
        for (final drama in snapshot.favorites)
          drama.id:
              snapshot.followStates[drama.id] ?? FollowState.initial(drama),
      };
      final history = snapshot.history.toList()
        ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
      final searches = snapshot.recentSearches
          .take(webDavMaxRecentSearches)
          .toList();
      final activeSearchKeys = {
        for (final entry in searches)
          if (entry.trim().isNotEmpty) recentSearchKey(entry),
      };
      final prunedMeta = snapshot.meta.prune(
        activeFavoriteIds: favorites.keys.toSet(),
        activeSearchKeys: activeSearchKeys,
      );
      final nextUserSettings = {..._userSettings, 'recentSearches': searches};
      await _write(_userFile(_current, 'followStates'), {
        for (final entry in states.entries) entry.key: entry.value.toJson(),
      });
      await _write(_userFile(_current, 'favorites'), [
        for (final drama in favorites.values) drama.toJson(),
      ]);
      await _write(_userFile(_current, 'history'), [
        for (final entry in history.take(webDavMaxHistory)) entry.toJson(),
      ]);
      await _write(_userFile(_current, 'settings'), nextUserSettings);
      await _write(_userFile(_current, 'syncMeta'), prunedMeta.toJson());
      _followStates
        ..clear()
        ..addAll(states);
      _favorites
        ..clear()
        ..addAll(favorites);
      _history
        ..clear()
        ..addEntries(
          history
              .take(webDavMaxHistory)
              .map((entry) => MapEntry(entry.drama.id, entry)),
        );
      _userSettings = nextUserSettings;
      _syncMeta = prunedMeta;
      applied = true;
      _notify();
    });
    return applied;
  }

  void _requireAdmin() {
    if (locked || !profile.admin) throw StateError(tr('仅管理员可以修改此设置'));
  }

  Future<void> _checkPin(LocalProfile target, String pin) async {
    if (DateTime.now().isBefore(_retryAfter)) {
      throw StateError(tr('密码输入过于频繁，请稍后再试'));
    }
    if (!await checkProfilePin(target, pin)) {
      _failures++;
      if (_failures >= 3) {
        _retryAfter = DateTime.now().add(
          Duration(seconds: (_failures * 2).clamp(0, 30)),
        );
      }
      throw StateError(tr('密码不正确'));
    }
    _failures = 0;
  }

  Future<void> _saveUsers(
    List<LocalProfile> profiles,
    String active,
    bool? forceLogin,
  ) => _write(_usersFile, {
    'profiles': [for (final profile in profiles) profile.toJson()],
    'active': active,
    'forceLogin': ?forceLogin,
  });

  Future<void> switchProfile(String id, {String pin = ''}) => _queue(() async {
    if (_configurationError != null) throw StateError(_configurationError!);
    final target = _profiles.firstWhere((profile) => profile.id == id);
    await _checkPin(target, pin);
    await _saveUsers(_profiles, id, _forceLogin);
    _current = id;
    _locked = false;
    try {
      await _loadUser();
    } on FileSystemException catch (error) {
      DiaryService.add('[存储] 读写本地记录失败，原有记录已保留：$error');
      _block(_unreadable);
    }
    _epoch++;
    _notify();
  });
  void lock() {
    if (!profile.protected) return;
    _locked = true;
    _epoch++;
    _notify();
  }

  Future<void> saveProfile({
    String? id,
    required String name,
    required List<String> sources,
    required bool download,
    bool browse = true,
    String? pin,
  }) => _queue(() async {
    _requireAdmin();
    final old = _profiles.where((profile) => profile.id == id).firstOrNull;
    final targetId = old?.id ?? randomProfileToken();
    final cleanName = name.trim();
    if (cleanName.isEmpty || cleanName.length > 40) {
      throw StateError(tr('用户名需要 1 至 40 个字符'));
    }
    if (sources.any((source) => !validSourceId(source))) {
      throw StateError(tr('站源无效'));
    }
    if (targetId != 'default' &&
        !_profiles.firstWhere((profile) => profile.admin).protected) {
      throw StateError(tr('请先为管理员设置密码，再创建或修改其他用户'));
    }
    if (old == null && _profiles.length >= 20) {
      throw StateError(tr('最多支持 20 个本地用户'));
    }
    var salt = old?.salt ?? '', hash = old?.pinHash ?? '';
    if (pin != null) {
      if (pin.isEmpty) {
        if (targetId == 'default' && _profiles.length > 1) {
          throw StateError(tr('存在其他用户时不能取消管理员密码'));
        }
        salt = '';
        hash = '';
      } else {
        if (pin.length < 6 || pin.length > 128) {
          throw StateError(tr('密码需要 6 至 128 个字符'));
        }
        salt = randomProfileToken();
        hash = await _pinHasher(pin, salt);
      }
    }
    _requireAdmin();
    final updated = LocalProfile(
      id: targetId,
      name: cleanName,
      admin: targetId == 'default',
      sources: sources.toSet().toList(),
      download: download,
      browse: targetId == 'default' ? true : browse,
      salt: salt,
      pinHash: hash,
    );
    final profiles =
        [
          for (final profile in _profiles)
            if (profile.id != targetId) profile,
          updated,
        ]..sort(
          (a, b) => a.admin
              ? -1
              : b.admin
              ? 1
              : a.name.compareTo(b.name),
        );
    await _saveUsers(profiles, _current, _forceLogin);
    _profiles = profiles;
    _notify();
  });
  Future<void> deleteProfile(String id) => _queue(() async {
    _requireAdmin();
    if (id == 'default') throw StateError(tr('不能删除管理员'));
    final profiles = _profiles.where((profile) => profile.id != id).toList();
    await _saveUsers(profiles, _current, _forceLogin);
    _profiles = profiles;
    await files.remove('users/$id').catchError((Object _) {});
    _notify();
  });

  Future<String> exportBackup({Iterable<String> modules = const []}) async {
    await _writes.catchError((Object _) {});
    _requireAdmin();
    final libraries = <String, Object?>{};
    for (final profile in _profiles) {
      Future<Object?> read(String name) =>
          _readFile(_userFile(profile.id, name));
      final settings = _map(await read('settings'));
      final favorites = _list(await read('favorites'));
      final ids = {
        for (final row in favorites)
          if (row is Map) row['id'],
      };
      libraries[profile.id] = {
        'history': _list(await read('history')),
        'favorites': favorites,
        'favoriteActresses': _list(await read('favoriteActresses')),
        'followStates': _map(await read('followStates'))
          ..removeWhere((id, _) => !ids.contains(id)),
        'source': settings['source'] is String ? settings['source'] : '',
        'playback': _map(settings['playback']),
        'downloadPreferences': _map(settings['downloadPreferences']),
        'recentSearches': _list(settings['recentSearches']),
      };
    }
    final content = jsonEncode({
      'schema': 1,
      'app': 'zhenguojian',
      'profiles': _profiles.map((profile) => profile.toJson()).toList(),
      'displayMode': displayMode,
      'themeMode': themeMode,
      'language': language,
      'followSystemColor': followSystemColor,
      'themeColor': themeColor.name,
      'pureBlack': pureBlack,
      'exploreBanner': exploreBanner,
      'slidePages': slidePages,
      'blurCoversButton': blurCoversButton,
      'blurCoversLaunch': blurCoversLaunch,
      'blurAllCovers': blurAllCovers,
      'forceLogin': forceLogin,
      'checkUpdates': checkUpdates,
      'shareUsage': shareUsage,
      'exportAfterDownload': autoExport,
      'deleteAfterAutoExport': deleteAfterAutoExport,
      'deleteAfterManualExport': deleteAfterManualExport,
      'televisionKeyboard': televisionKeyboard,
      'startupTab': startupTab,
      'feedPreheat': feedPreheat,
      'feedPreheatDepth': feedPreheatDepth,
      'sourceSwitches': _sanitizeSourceSwitches(_settings['sourceSwitches']),
      'sourceOrder': sourceOrder,
      'modules': modules.where(validSourceId).toSet().toList(),
      'libraries': libraries,
    });
    if (utf8.encode(content).length > 8 * 1024 * 1024) {
      throw StateError(tr('备份超过 8 MiB 保存上限，请先整理记录；尚未写出备份文件'));
    }
    validateBackup(content);
    return content;
  }

  Map<String, dynamic> validateBackup(String content) {
    if (utf8.encode(content).length > 8 * 1024 * 1024) {
      throw FormatException(tr('备份文件过大'));
    }
    final data = jsonDecode(content) as Map<String, dynamic>;
    if (data['schema'] != 1 || data['app'] != 'zhenguojian') {
      throw FormatException(tr('不支持的备份格式'));
    }
    final profiles = _readProfiles(data['profiles']);
    if (data.containsKey('themeMode') &&
        !_themeModes.contains(data['themeMode'])) {
      throw FormatException(tr('备份主题设置无效'));
    }
    if (data.containsKey('language') &&
        !_languages.contains(data['language'])) {
      throw FormatException(tr('备份语言设置无效'));
    }
    if (data.containsKey('followSystemColor') &&
            data['followSystemColor'] is! bool ||
        data.containsKey('themeColor') &&
            ThemeColor.byName(data['themeColor']) == null) {
      throw FormatException(tr('备份主题色设置无效'));
    }
    if (data.containsKey('blurCoversLaunch') &&
        !coverBlurLaunchModes.containsKey(data['blurCoversLaunch'])) {
      throw FormatException(tr('备份封面模糊设置无效'));
    }
    if (data.containsKey('forceLogin') && data['forceLogin'] is! bool) {
      throw FormatException(tr('备份登录设置无效'));
    }
    if (data.containsKey('startupTab') &&
        !_startupTabs.contains(data['startupTab'])) {
      throw FormatException(tr('备份启动页设置无效'));
    }
    if (data.containsKey('feedPreheat') &&
        !_feedPreheatModes.contains(data['feedPreheat'])) {
      throw FormatException(tr('备份推荐预热设置无效'));
    }
    if (data.containsKey('feedPreheatDepth') &&
        !_feedPreheatDepths.contains(data['feedPreheatDepth'])) {
      throw FormatException(tr('备份推荐预热强度无效'));
    }
    if (_backupFlags.any(
      (key) => data.containsKey(key) && data[key] is! bool,
    )) {
      throw FormatException(tr('备份设置无效'));
    }
    // 站源开关只用于内存中的开关查表，不参与文件路径构造；
    // 历史备份/本机残留可能存在非法键、非布尔值或超过 100 项，
    // 直接清洗比整份备份拒绝更稳妥，避免用户无法导出或恢复。
    data['sourceSwitches'] = _sanitizeSourceSwitches(data['sourceSwitches']);
    if (data['sourceOrder'] case final Object order) {
      if (order is! List ||
          order.length > 100 ||
          order.any((id) => id is! String || !validSourceId(id))) {
        throw FormatException(tr('备份站源顺序无效'));
      }
    }
    if (data['modules'] case final Object modules) {
      if (modules is! List ||
          modules.length > 100 ||
          modules.any((id) => id is! String || !validSourceId(id))) {
        throw FormatException(tr('备份模块列表无效'));
      }
    }
    final libraries = data['libraries'] as Map;
    for (final profile in profiles) {
      final library = libraries[profile.id] as Map;
      final history = library['history'] as List,
          favorites = library['favorites'] as List;
      if (history.length > 300 || favorites.length > 20000) {
        throw FormatException(tr('备份记录过多'));
      }
      for (final row in history) {
        WatchEntry.fromJson(Map<String, dynamic>.from(row as Map));
      }
      for (final row in favorites) {
        Drama.fromJson(Map<String, dynamic>.from(row as Map));
      }
      final favoriteActresses = library['favoriteActresses'] as List? ?? [];
      if (favoriteActresses.length > 20000) {
        throw FormatException(tr('备份演员记录过多'));
      }
      for (final row in favoriteActresses) {
        FavoriteActress.fromJson(Map<String, dynamic>.from(row as Map));
      }
      final states = library['followStates'] as Map? ?? {};
      final favoriteIds = favorites.map((row) => (row as Map)['id']).toSet();
      if (states.length > 20000 ||
          states.keys.any((id) => id is! String || !favoriteIds.contains(id))) {
        throw FormatException(tr('备份追剧状态无效'));
      }
      for (final row in states.values) {
        FollowState.fromJson(Map<String, dynamic>.from(row as Map));
      }
      if (library['source'] is! String) {
        throw FormatException(tr('备份设置无效'));
      }
      PlaybackPreferences.fromJson(
        Map<String, dynamic>.from(library['playback'] as Map? ?? {}),
      );
      DownloadPreferences.fromJson(
        Map<String, dynamic>.from(library['downloadPreferences'] as Map? ?? {}),
      );
      final searches = library['recentSearches'] as List? ?? [];
      if (searches.length > webDavMaxRecentSearches ||
          searches.any(
            (value) =>
                value is! String || value.runes.length > webDavMaxSearchRunes,
          )) {
        throw FormatException(tr('备份搜索记录无效'));
      }
    }
    return data;
  }

  Future<void> _installBackup(Map<String, dynamic> data) async {
    final profiles = _readProfiles(data['profiles']);
    final libraries = data['libraries'] as Map;
    final contents = <String, Object?>{
      _settingsFile: {
        ..._settings,
        'displayMode': _displayModes.contains(data['displayMode'])
            ? data['displayMode']
            : 'auto',
        if (data['themeMode'] case final String mode) 'themeMode': mode,
        if (data['language'] case final String language) 'language': language,
        if (data['followSystemColor'] case final bool follow)
          'followSystemColor': follow,
        if (ThemeColor.byName(data['themeColor']) case final color?)
          'themeColor': color.name,
        for (final key in _backupFlags)
          if (data[key] case final bool value) key: value,
        if (_startupTabs.contains(data['startupTab']))
          'startupTab': data['startupTab'],
        if (_feedPreheatModes.contains(data['feedPreheat']))
          'feedPreheat': data['feedPreheat'],
        if (_feedPreheatDepths.contains(data['feedPreheatDepth']))
          'feedPreheatDepth': data['feedPreheatDepth'],
        if (data['sourceSwitches'] case final Map switches)
          'sourceSwitches': _sanitizeSourceSwitches(switches),
        if (data['sourceOrder'] case final List order) 'sourceOrder': order,
        if (data['blurCoversLaunch'] case final String mode)
          'blurCoversLaunch': mode
        else if (data['blurCoversOnLaunch'] case final bool launch)
          'blurCoversLaunch': launch ? 'all' : 'off',
      },
      _usersFile: {
        'profiles': [for (final profile in profiles) profile.toJson()],
        'active': profiles.firstWhere((profile) => profile.admin).id,
        if (data['forceLogin'] case final bool force) 'forceLogin': force,
      },
    };
    for (final profile in profiles) {
      final library = libraries[profile.id] as Map;
      contents.addAll({
        _userFile(profile.id, 'history'): library['history'],
        _userFile(profile.id, 'favorites'): library['favorites'],
        _userFile(profile.id, 'favoriteActresses'):
            library['favoriteActresses'] ?? [],
        _userFile(profile.id, 'followStates'): library['followStates'] ?? {},
        _userFile(profile.id, 'followChecks'): const {},
        _userFile(profile.id, 'settings'): {
          'source': library['source'],
          'playback': library['playback'] ?? {},
          'downloadPreferences': library['downloadPreferences'] ?? {},
          'recentSearches': library['recentSearches'] ?? [],
        },
      });
    }
    try {
      await files.replaceAll(contents);
    } catch (_) {
      throw StateError(tr('未能保存，原有记录已保留；请检查存储空间和权限后重试'));
    }
    await _removeLegacy();
    await _initialize();
    _restoredModules = [
      if (data['modules'] case final List modules) ...modules.cast<String>(),
    ];
    _epoch++;
    _notify();
  }

  Future<void> importBackup(String content) => _queue(() async {
    _requireAdmin();
    await _installBackup(validateBackup(content));
  });

  Future<LocalProfile?> _originalAdmin() async {
    Object? records;
    try {
      final users = await files.read(_usersFile);
      if (users is Map) records = users['profiles'];
    } catch (_) {}
    if (records == null) {
      try {
        final raw = preferences.getString(LocalSnapshot.storageKey);
        final values = raw == null
            ? null
            : (jsonDecode(raw) as Map)['values'] as Map;
        records = jsonDecode(
          (values?['profiles'] as String?) ??
              preferences.getString('profiles') ??
              '[]',
        );
      } catch (_) {}
    }
    for (final row in _list(records)) {
      if (row is Map && row['admin'] == true) {
        try {
          return LocalProfile.fromJson(Map<String, dynamic>.from(row));
        } catch (_) {}
      }
    }
    return null;
  }

  Future<void> recoverBackup(String content, {required String pin}) =>
      _queue(() async {
        if (_configurationError == null) throw StateError(tr('请从设置中恢复备份'));
        final data = validateBackup(content);
        final originalAdmin = await _originalAdmin();
        final backupAdmin = _readProfiles(
          data['profiles'],
        ).firstWhere((profile) => profile.admin);
        final verifier = originalAdmin?.protected == true
            ? originalAdmin!
            : backupAdmin;
        if (!verifier.protected) {
          throw StateError(tr('无法验证管理员身份，请使用包含管理员密码的备份恢复'));
        }
        await _checkPin(verifier, pin);
        await _installBackup(data);
      });

  Future<String> exportRecoveryData() async {
    if (_configurationError == null) throw StateError(tr('请从设置中导出备份'));
    return jsonEncode({
      'app': 'zhenguojian',
      'recovery': true,
      'values': {
        for (final key in preferences.getKeys())
          if (LocalSnapshot.legacy(key)) key: preferences.get(key),
      },
      'files': await files.dump(),
    });
  }

  Future<void> reload() => _queue(() async {
    final previousProfiles = _configurationError == null
        ? jsonEncode(_profiles)
        : null;
    final previousId = _current;
    final previousLocked = locked;
    await preferences.reload();
    await _initialize();
    if (_configurationError == null &&
        previousProfiles == jsonEncode(_profiles) &&
        previousId == _current) {
      _locked = previousLocked;
    } else {
      _epoch++;
    }
    _notify();
  });

  Future<void> _queue(Future<void> Function() action) {
    _writes = _writes
        .catchError((Object _) {})
        .then((_) => _erased ? null : action());
    return _writes;
  }

  @override
  void dispose() {
    _disposed = true;
    _syncListeners.clear();
    mineTabTick.dispose();
    super.dispose();
  }
}
