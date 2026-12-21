import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';

import '../../app_language.dart';
import '../../biometric_auth.dart';
import '../../core_bridge.dart';
import '../../dynamic_password.dart';
import '../../local_store.dart';
import '../../models.dart';
import '../../password_attempt_guard.dart';
import '../../source_account.dart';
import '../../source_modules.dart';
import '../app_scope.dart';
import '../settings/settings_rows.dart';
import '../users/password_dialog.dart';
import 'module_install.dart';
import 'baibao_manager.dart';
import '../settings/source_account_view.dart';
import '../widgets/bar_button.dart';
import '../widgets/focus_ring.dart';
import '../widgets/form_text_field.dart';
import '../widgets/group_card.dart';

class ModulesPage extends StatefulWidget {
  const ModulesPage({super.key, required this.store});
  final LocalStore store;

  @override
  State<ModulesPage> createState() => _ModulesPageState();
}

/// 百宝袋普通视图解锁状态：持久化到本机（百宝袋码 30 天内有效；超级密码与
/// 有效 Token 永久有效）。管理入口另由有效 GitHub Token 决定，与此无关。
/// 这里保留一份进程内存镜像，便于验证后立即响应；真值以 store.baibaoUnlocked 为准。
bool _baibaoUnlocked = false;

bool _looksLikeGithubToken(String value) =>
    value.startsWith('ghp_') ||
    value.startsWith('github_pat_') ||
    value.startsWith('gho_') ||
    value.startsWith('ghu_') ||
    value.startsWith('ghs_') ||
    value.startsWith('ghr_');

/// 管理入口可见性：由本机保存且验证通过的 GitHub Token 决定。
/// 进程内存态，token 变化时同步更新（保存成功/失效/退出）。
bool _baibaoManagerSignedIn = false;

ModuleIndexEntry? _updateFor(SourceModule module, ModuleIndexEntry? entry) =>
    entry != null &&
        module.error.isEmpty &&
        isNewerModuleVersion(entry.version, module.version)
    ? entry
    : null;

List<SourceModule> _arranged(List<SourceModule> modules, List<String> order) {
  final byId = {for (final module in modules) module.id: module};
  return [for (final id in order) ?byId.remove(id), ...byId.values];
}

// 前三个 tab 都是「已安装」的子集视图，共用同一套批量操作。
const _tabIndexInstalled = 0;
const _tabIndexNormal = 1;
const _tabIndexAdult = 2;
const _tabIndexBaibao = 3;

// 从左到右：已安装（全部）/普通（非限制级）/限制级/百宝袋/手动。
const _tabLabels = ['已安装', '普通', '限制级', '百宝袋', '手动'];

class _ModulesPageState extends State<ModulesPage>
    with SingleTickerProviderStateMixin {
  late final _tabs = TabController(length: _tabLabels.length, vsync: this)
    ..addListener(_tabChanged);
  List<SourceModule>? _modules;
  List<String>? _moving;
  String? _error;
  ModuleStore? _index;
  ModuleStore? _baibaoIndex;
  String? _baibaoIndexError;
  bool _busy = false;
  final _groupsScope = FocusScopeNode(
    debugLabel: 'modules-groups',
    traversalEdgeBehavior: TraversalEdgeBehavior.parentScope,
  );
  final _detailScope = FocusScopeNode(
    debugLabel: 'modules-detail',
    traversalEdgeBehavior: TraversalEdgeBehavior.parentScope,
  );
  final _groupFocus = [for (final _ in _tabLabels) FocusNode()];
  final _searchController = TextEditingController();
  var _query = '';
  var _detailFocused = false;
  // 批量操作模式（手机端「已安装 / 普通 / 限制」页）：选中集合。
  bool _batchMode = false;
  final Set<String> _selected = {};
  int _lastTabIndex = 0;
  var _baibaoUpgradePending = false;

  LocalStore get _store => widget.store;

  AppRepository get _repository => AppScope.of(context).repository;

  bool get _canInstall => _store.profile.admin && !_store.locked && !_busy;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      // 恢复持久化的百宝袋普通解锁态（普通码 30 天，超级码/Token 永久）。
      _baibaoUnlocked = _store.baibaoUnlocked;
      _refresh();
      _loadIndex();
      // 未解锁/已过期不拉取百宝袋索引，也不再提示百宝袋新版更新。
      if (_baibaoUnlocked) _loadBaibaoIndex();
      _restoreManagerSignIn();
    });
  }

  @override
  void dispose() {
    _tabs.dispose();
    _searchController.dispose();
    _groupsScope.dispose();
    _detailScope.dispose();
    for (final node in _groupFocus) {
      node.dispose();
    }
    super.dispose();
  }

  void _tabChanged() {
    if (_tabs.indexIsChanging || _tabs.index == _lastTabIndex) return;
    _lastTabIndex = _tabs.index;
    // 切换 tab 时清空已选，避免其它子页的选中项被批量启停/卸载误操作。
    // 离开已安装类 tab（已安装/普通/限制）再退出批量，避免批量态残留、无法退出。
    if (_batchMode) {
      _selected.clear();
      if (_tabs.index > _tabIndexAdult) _batchMode = false;
    }
    // 百宝袋：解锁态到期/失效时立刻作废缓存索引并重新走门禁。
    // 有有效 token 的管理员直接放行（不弹密码）；普通用户才走动态密码门。
    if (_tabs.index == _tabIndexBaibao && !_store.baibaoUnlocked) {
      _baibaoUnlocked = false;
      _baibaoIndex = null;
      _baibaoIndexError = null;
    }
    if (_tabs.index == _tabIndexBaibao && !_baibaoUnlocked) {
      unawaited(_enterBaibao());
    }
    setState(() {});
  }

  /// 进入百宝袋的统一门禁：
  /// - 本机有有效 GitHub Token（管理员）→ 直接放行，不弹密码，管理入口可见；
  /// - 没有 token 或 token 失效 → 弹密码框：输入百宝袋时效码/超级密码为普通查看者，也可现场粘 token 登录。
  Future<void> _enterBaibao() async {
    if (!mounted || _baibaoUnlocked) return;
    // 启动恢复已完成且有效：直接放行，无需重复网络验证。
    if (_baibaoManagerSignedIn) {
      if (!_store.baibaoTokenUnlocked) {
        await _store.setBaibaoTokenUnlocked(true);
      }
      if (mounted) setState(() => _baibaoUnlocked = true);
      if (_baibaoIndex == null) unawaited(_loadBaibaoIndex());
      return;
    }
    // 本机可能保存了 token 但恢复仍在进行，这里独立验证一次。
    final token = await loadBaibaoToken();
    if (token.isNotEmpty) {
      try {
        await _repository.manageVerifyToken(token);
        await _store.setBaibaoTokenUnlocked(true);
        if (!mounted) return;
        setState(() {
          _baibaoManagerSignedIn = true;
          _baibaoUnlocked = true;
        });
        if (_baibaoIndex == null) unawaited(_loadBaibaoIndex());
        return;
      } catch (_) {
        // 失效交由 _restoreManagerSignIn 清理；这里按无 token 处理，走密码门。
      }
    }
    if (!mounted) return;
    await _verifyBaibao();
  }

  /// 密码框：输入百宝袋时效码或超级密码是普通查看者（看不到管理入口）；
  /// 粘贴 GitHub Token 则验证通过后置管理登录态，管理入口随之可见。
  Future<void> _verifyBaibao() async {
    final guard = PasswordAttemptGuard('baibao');
    final locked = await guard.remainingSeconds();
    if (!mounted) return;
    if (locked > 0) {
      _show(tr('输错次数过多，请 {0} 秒后重试', [locked]));
      return;
    }
    var permanentUnlock = false;
    var fullUnlock = false;
    var tokenUnlock = false;
    final ok = await showPasswordDialog(
      context,
      title: '百宝袋',
      helper: '请输入密码查看插件',
      onSubmit: (input) async {
        // 弹框期间可能已因连续输错触发锁定，每次提交都重新检查，
        // 防止锁定后输入正确密码绕过。
        final dialogLocked = await guard.remainingSeconds();
        if (dialogLocked > 0) {
          throw StateError(tr('输错次数过多，请 {0} 秒后重试', [dialogLocked]));
        }
        final value = input.trim();
        if (matchesBaibaoPassword(value)) {
          // 超级密码解锁永久有效且含限制级；普通百宝袋码仅 30 天、只看普通模块。
          permanentUnlock = isSuperPassword(value);
          fullUnlock = permanentUnlock;
          await guard.reset();
          return;
        }
        if (matchesBaibaoFullPassword(value)) {
          // 含限制级百宝袋码：30 天有效，可见普通+限制级模块。
          fullUnlock = true;
          await guard.reset();
          return;
        }
        // 只有形如 GitHub Token 的输入才走 token 验证；其余一律当密码错误，
        // 避免向普通用户暴露管理机制。Token 不参与密码试错计数。
        final looksLikeToken = _looksLikeGithubToken(value);
        if (!looksLikeToken) {
          final guardState = await guard.recordFailure();
          if (guardState < 0) {
            throw StateError(tr('输错次数过多，已锁定 {0} 秒', [-guardState]));
          }
          throw StateError(tr('密码错误，还可尝试 {0} 次', [guardState]));
        }
        try {
          await _repository.manageVerifyToken(value);
        } catch (failure) {
          throw StateError('Token 验证失败：$failure');
        }
        await saveBaibaoToken(value);
        await _store.setBaibaoTokenUnlocked(true);
        await guard.reset();
        _baibaoManagerSignedIn = true;
        tokenUnlock = true;
      },
    );
    if (!mounted) return;
    // 验证通过即解锁并持久化：普通码 30 天；含限制码 30 天；超级密码永久；
    // Token 仅置登录态（不写基础档位），退出登录后回落原档位。
    if (ok) {
      if (permanentUnlock) {
        await _store.setBaibaoUnlockedForever();
      } else if (!tokenUnlock) {
        if (fullUnlock) {
          await _store.setBaibaoFullUnlocked();
        } else {
          await _store.setBaibaoUnlocked();
        }
      }
      if (mounted) setState(() => _baibaoUnlocked = true);
      if (_baibaoIndex == null) unawaited(_loadBaibaoIndex());
    }
  }

  /// 启动时静默恢复管理登录态：本机有 Token 且仍有效则管理入口可见；
  /// 已失效的 Token 会被清除，入口保持隐藏。
  /// 退出登录/Token 失效后，百宝袋回到进入 Token 之前的档位（普通/含限制/上锁）。
  Future<void> _restoreManagerSignIn() async {
    // 旧版把 Token 登录写成了永久解锁（baibaoUnlockedForever），升级后首次启动
    // 迁移一次：有 Token 说明该永久标记来自 Token，转为独立的 Token 登录态，
    // 这样退出登录时能回落到原基础档位；纯超级密码用户（无 Token）保持永久。
    if (!_store.baibaoUnlockModelV2) {
      final legacyToken = await loadBaibaoToken();
      if (legacyToken.isNotEmpty) {
        if (_store.baibaoUnlockedForever) {
          await _store.clearBaibaoUnlockedForever();
        }
        await _store.setBaibaoTokenUnlocked(true);
      }
      await _store.markBaibaoUnlockModelV2();
    }
    final token = await loadBaibaoToken();
    if (token.isEmpty) {
      if (_store.baibaoTokenUnlocked) {
        await _store.setBaibaoTokenUnlocked(false);
      }
      if (!mounted) return;
      final unlocked = _store.baibaoUnlocked;
      setState(() {
        _baibaoManagerSignedIn = false;
        _baibaoUnlocked = unlocked;
        if (!unlocked) {
          _baibaoIndex = null;
          _baibaoIndexError = null;
        }
      });
      if (unlocked && _baibaoIndex == null) unawaited(_loadBaibaoIndex());
      return;
    }
    try {
      await _repository.manageVerifyToken(token);
      // 有效 Token：进入 Token 登录态（解锁含限制级，不改基础档位）。
      if (!_store.baibaoTokenUnlocked) {
        await _store.setBaibaoTokenUnlocked(true);
      }
      if (!mounted) return;
      setState(() {
        _baibaoManagerSignedIn = true;
        _baibaoUnlocked = true;
      });
      if (_baibaoIndex == null) unawaited(_loadBaibaoIndex());
    } catch (failure) {
      final message = '$failure';
      if (message.contains('401') ||
          message.contains('403') ||
          message.contains('无效') ||
          message.contains('权限不足')) {
        await clearBaibaoToken();
        await _store.setBaibaoTokenUnlocked(false);
        if (!mounted) return;
        final unlocked = _store.baibaoUnlocked;
        setState(() {
          _baibaoManagerSignedIn = false;
          _baibaoUnlocked = unlocked;
          if (!unlocked) {
            _baibaoIndex = null;
            _baibaoIndexError = null;
          }
        });
      } else if (_baibaoManagerSignedIn && mounted) {
        setState(() => _baibaoManagerSignedIn = false);
      }
    }
  }

  Future<void> _refresh() async {
    try {
      final modules = await _repository.modules();
      if (mounted) {
        setState(() {
          _modules = modules;
          _error = null;
        });
      }
    } catch (failure) {
      if (mounted) setState(() => _error = '$failure');
    }
  }

  Future<void> _loadIndex() async {
    // 索引用于「已安装」页的模块更新检测；加载失败则保持 null（不显示更新）。
    try {
      final index = await _repository.moduleIndex();
      if (mounted) setState(() => _index = index);
    } catch (_) {
      // 静默降级：无网络时不影响本地已安装模块的使用。
    }
  }

  Future<void> _loadBaibaoIndex() async {
    // 解锁态已到期/失效：不拉取索引，也清掉缓存，避免用于更新检测。
    if (!_store.baibaoUnlocked) {
      if (mounted) {
        setState(() {
          _baibaoUnlocked = false;
          _baibaoIndex = null;
          _baibaoIndexError = null;
        });
      }
      return;
    }
    setState(() {
      _baibaoIndex = null;
      _baibaoIndexError = null;
    });
    try {
      final index = await _repository.baibaoIndex();
      if (mounted) setState(() => _baibaoIndex = index);
    } catch (failure) {
      if (mounted) setState(() => _baibaoIndexError = '$failure');
    }
  }

  Future<void> _manageBaibao() async {
    final index = _baibaoIndex;
    if (index == null) {
      _show(tr('百宝袋索引尚未加载，请稍后重试'));
      return;
    }
    final installed = _modules ?? const <SourceModule>[];
    final changed = await showBaibaoManager(
      context,
      repository: _repository,
      index: index,
      installedIds: {for (final module in installed) module.id},
      installedModules: installed,
    );
    // 管理器里可能退出登录/清除了失效 Token，返回后重新同步入口可见性。
    await _restoreManagerSignIn();
    if (changed == true && mounted) {
      await _loadBaibaoIndex();
    }
  }

  void _show(String message) {
    if (mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(message)));
    }
  }

  Future<void> _run(Future<void> Function() work) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await work();
    } catch (failure) {
      final message = '$failure';
      _show(message);
      // 索引里有、文件却已不存在（多半是 CDN 返回了旧索引）：自动重拉百宝袋索引。
      if (message.contains('已下架')) unawaited(_loadBaibaoIndex());
    } finally {
      if (mounted) setState(() => _busy = false);
      await _refresh();
    }
  }

  Future<void> _installIndexed(ModuleIndexEntry entry) => _run(
    () async => _install(
      await _repository.prepareModule(
        indexed: entry.id,
        bundled: entry.bundled,
        // 百宝袋优先：更新一个来自百宝袋的模块时，必须从百宝袋下载，
        // 不能用 id 去旧的在线仓库找同名模块（否则会装回 1.0.9 旧版）。
        baibao: ((_baibaoUnlocked ? _baibaoIndex?.entries : null) ??
                const <ModuleIndexEntry>[])
            .any((candidate) => candidate.id == entry.id),
      ),
    ),
  );

  Future<void> _installBaibaoIndexed(ModuleIndexEntry entry) => _run(
    () async => _install(
      await _repository.prepareModule(
        indexed: entry.id,
        bundled: entry.bundled,
        baibao: true,
      ),
    ),
  );

  Future<void> _install(SourceModule module) async {
    if (!mounted) return;
    final accepted = await showDialog<bool>(
      context: context,
      builder: (_) => _ModuleDialog(module: module, install: true),
    );
    if (accepted != true) return;
    _show(await _applyInstall(module) ?? '${module.name} 已安装');
  }

  Future<String?> _applyInstall(SourceModule module) =>
      applyModuleInstall(_repository, _store, module);

  Future<void> _installAllBaibao(List<ModuleIndexEntry> entries) async {
    final accepted = await showDialog<bool>(
      context: context,
      builder: (_) => BatchInstallDialog(
        entries: entries,
        title: '安装 ${entries.length} 个插件？',
        message: '这些插件会逐个安装并启用。',
      ),
    );
    if (accepted != true) return;
    await _run(
      () async => _show(
        await installIndexedModules(_repository, _store, entries, baibao: true),
      ),
    );
  }

  Future<void> _installFile() => _run(() async {
    final files = await FilePicker.pickFiles(
      type: FileType.custom,
      allowedExtensions: ['zip'],
    );
    if (files.isEmpty) return;
    final tasks = <({String label, Future<SourceModule> Function() prepare})>[];
    for (var i = 0; i < files.length; i++) {
      final file = files[i];
      final label = file.name;
      tasks.add((
        label: label,
        prepare: () async {
          var location = file.path;
          if (location == null) {
            final size = await file.length();
            if (size == null || size > 8 * 1024 * 1024) {
              throw AppFailure('安装包过大或无法读取');
            }
            location = path.join(
              (await getApplicationCacheDirectory()).path,
              'module-picked-$i.zip',
            );
            await File(location).writeAsBytes(await file.readAsBytes());
          }
          return _repository.prepareModule(file: location);
        },
      ));
    }
    final result = await installPreparedModulesDetailed(_repository, _store, tasks);
    if (!mounted) return;
    await showBatchInstallResult(context, result);
  });

  Future<void> _installAddress() async {
    final raw = await showDialog<String>(
      context: context,
      builder: (_) => const _AddressDialog(),
    );
    if (raw == null) return;
    final addresses = raw
        .split(RegExp(r'[\n,，]+'))
        .map((address) => address.trim())
        .where((address) => address.isNotEmpty)
        .toList();
    if (addresses.isEmpty) return;
    final tasks = [
      for (final address in addresses)
        (
          label: address,
          prepare: () => _repository.prepareModule(url: address),
        ),
    ];
    await _run(() async {
      final result = await installPreparedModulesDetailed(
        _repository,
        _store,
        tasks,
      );
      if (!mounted) return;
      await showBatchInstallResult(context, result);
    });
  }

  Future<void> _uninstall(SourceModule module) async {
    if (await _confirmUninstall(module)) await _remove(module);
  }

  Future<bool> _confirmUninstall(SourceModule module) async {
    final accepted = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('卸载 ${module.name}？'),
        content: const Text('该站源的追剧、观看记录和已下载视频会保留，但在重新安装前不再显示，正在下载的集会暂停。'),
        actions: [
          FocusRing(
            radius: 20,
            child: TextButton(
              autofocus: true,
              onPressed: () => Navigator.pop(context, false),
              child: const Text('取消'),
            ),
          ),
          FocusRing(
            radius: 20,
            child: FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('卸载'),
            ),
          ),
        ],
      ),
    );
    return accepted == true;
  }

  Future<void> _remove(SourceModule module) => _run(() async {
    if (_repository.supportsDownloads && SourceSite.isAvailable(module.id)) {
      await _repository.controlDownloads('pauseSource', id: module.id);
    }
    await _repository.uninstallModule(module.id);
    _show('${module.name} 已卸载');
  });

  Future<void> _toggle(SourceModule module, bool value) {
    final repository = _repository;
    return saveSetting(context, () async {
      await _store.setSourceEnabled(module.id, value);
      if (!value && repository.supportsDownloads) {
        await repository.controlDownloads('pauseSource', id: module.id);
      }
    });
  }

  ValueChanged<bool>? _toggleFor(SourceModule module) =>
      _store.profile.admin &&
          module.error.isEmpty &&
          SourceSite.isAvailable(module.id)
      ? (value) => _toggle(module, value)
      : null;

  // ===== 批量操作（手机端「已安装 / 普通 / 限制」页）=====

  /// 已安装类 tab 的限制级过滤：null=全部（已安装），false=普通，true=限制。
  /// 百宝袋/手动不展示已安装列表，返回 null 不会被使用。
  bool? get _installedTabAdultFilter => switch (_tabs.index) {
    _tabIndexNormal => false,
    _tabIndexAdult => true,
    _ => null,
  };

  /// 当前已安装类 tab、经分级与搜索过滤后的模块，供列表与批量全选使用。
  /// 三个 tab 共用：普通只看非限制级，限制只看限制级，已安装看全部。
  List<SourceModule> get _batchCandidates {
    var modules = _arranged(
      _modules ?? const <SourceModule>[],
      _moving ?? [for (final site in SourceSite.allValues) site.id],
    );
    final adultFilter = _installedTabAdultFilter;
    if (adultFilter != null) {
      modules = modules.where((m) => m.adult == adultFilter).toList();
    }
    if (_query.trim().isNotEmpty) {
      modules = modules
          .where((m) => _matches(m.id, m.name, m.description))
          .toList();
    }
    return modules;
  }

  /// 批量模式下实际可选（管理员、模块无错误、站源可用）的模块。
  List<SourceModule> get _batchSelectable => _batchCandidates
      .where(
        (m) =>
            _store.profile.admin &&
            m.error.isEmpty &&
            SourceSite.isAvailable(m.id),
      )
      .toList();

  void _enterBatch() {
    if (!_store.profile.admin) {
      _show('需要管理员权限');
      return;
    }
    setState(() {
      _batchMode = true;
      _selected.clear();
    });
  }

  void _exitBatch() => setState(() {
    _batchMode = false;
    _selected.clear();
  });

  void _toggleSelected(String id) => setState(() {
    if (!_selected.remove(id)) _selected.add(id);
  });

  void _selectAllCurrent() => setState(() {
    final ids = _batchSelectable.map((m) => m.id).toList();
    final allSelected = ids.isNotEmpty && ids.every(_selected.contains);
    if (allSelected) {
      _selected.removeAll(ids);
    } else {
      _selected.addAll(ids);
    }
  });

  /// 批量启动/停止：仅对选中且状态不同的可操作模块生效，复用单开关的下载暂停策略。
  Future<void> _batchSetEnabled(bool value) async {
    if (!_store.profile.admin) return;
    final repository = _repository;
    final targets = _batchSelectable
        .where((m) => _selected.contains(m.id) && _store.sourceEnabled(m.id) != value)
        .toList();
    if (targets.isEmpty) {
      _show(value ? '选中模块都已启动' : '选中模块都已关闭');
      return;
    }
    await saveSetting(context, () async {
      await _store.setSourcesEnabled(targets.map((m) => m.id), value);
      if (!value && repository.supportsDownloads) {
        for (final module in targets) {
          await repository.controlDownloads('pauseSource', id: module.id);
        }
      }
    });
    if (mounted) {
      _show(value ? '已启动 ${targets.length} 个模块' : '已关闭 ${targets.length} 个模块');
      setState(() => _selected.clear());
    }
  }

  Future<void> _batchUninstall() async {
    if (!_store.profile.admin || _selected.isEmpty) return;
    final targets = (_modules ?? const <SourceModule>[])
        .where((m) => _selected.contains(m.id))
        .toList();
    if (targets.isEmpty) return;
    final accepted = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('卸载选中的 ${targets.length} 个模块？'),
        content: const Text('各站源的追剧、观看记录和已下载视频会保留，但重新安装前不再显示，正在下载的集会暂停。'),
        actions: [
          FocusRing(
            radius: 20,
            child: TextButton(
              autofocus: true,
              onPressed: () => Navigator.pop(context, false),
              child: const Text('取消'),
            ),
          ),
          FocusRing(
            radius: 20,
            child: FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('批量卸载'),
            ),
          ),
        ],
      ),
    );
    if (accepted != true || !mounted) return;
    await _run(() async {
      final repository = _repository;
      for (final module in targets) {
        if (repository.supportsDownloads && SourceSite.isAvailable(module.id)) {
          await repository.controlDownloads('pauseSource', id: module.id);
        }
        await repository.uninstallModule(module.id);
      }
      if (mounted) {
        _show('已卸载 ${targets.length} 个模块');
        _selected.clear();
      }
    });
  }

  Future<void> _details(SourceModule module) => showDialog<void>(
    context: context,
    builder: (_) => _ModuleDialog(module: module, install: false),
  );

  /// 模块卡片「诊断」按钮：读取模块写入账号配置里的抓取诊断并显示。
  /// 不进登录弹窗、不限管理员；没有诊断数据的模块给出明确提示。
  Future<void> _diagnose(SourceModule module) => showDialog<void>(
    context: context,
    builder: (_) => _DiagnosisDialog(
      source: module.id,
      name: module.name,
      repository: _repository,
    ),
  );

  Future<void> _menu(SourceModule module, ModuleIndexEntry? update) =>
      showDialog<void>(
        context: context,
        builder: (menu) => ListenableBuilder(
          listenable: _store,
          builder: (menu, _) {
            final enabled = _canInstall;
            return _ModuleMenu(
              module: module,
              update: update,
              enabled: _store.sourceEnabled(module.id),
              onToggle: _toggleFor(module),
              admin: _store.profile.admin,
              onUpdate: update != null && enabled
                  ? () {
                      Navigator.pop(menu);
                      _installIndexed(update);
                    }
                  : null,
              onUninstall: enabled
                  ? () async {
                      if (!await _confirmUninstall(module) || !menu.mounted) {
                        return;
                      }
                      Navigator.pop(menu);
                      await _remove(module);
                    }
                  : null,
            );
          },
        ),
      );

  Widget _list(List<Widget> children, {double extraBottom = 0}) =>
      ListView.separated(
        padding: AppScope.of(context).television
            ? EdgeInsets.fromLTRB(24, 8, televisionInset, 27 + extraBottom)
            : EdgeInsets.fromLTRB(16, 8, 16, 24 + extraBottom),
        itemCount: children.length,
        itemBuilder: (_, index) => children[index],
        separatorBuilder: (_, _) => const SizedBox(height: 12),
      );

  Future<void> _reorder(List<SourceModule> modules, int from, int to) async {
    final ids = [for (final module in modules) module.id];
    ids.insert(to, ids.removeAt(from));
    setState(() => _moving = ids);
    await saveSetting(context, () => _store.setSourceOrder(ids));
    if (mounted) setState(() => _moving = null);
  }

  Widget _reorderable(
    List<SourceModule> modules,
    List<Widget> header,
    Widget Function(SourceModule) card,
  ) => ReorderableListView(
    padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
    buildDefaultDragHandles: false,
    header: header.isEmpty
        ? null
        : Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: Column(spacing: 12, children: header),
          ),
    onReorderItem: (from, to) => _reorder(modules, from, to),
    proxyDecorator: (child, _, animation) => ScaleTransition(
      scale: Tween(begin: 1.0, end: 1.03).animate(animation),
      child: Material(type: MaterialType.transparency, child: child),
    ),
    children: [
      for (final (index, module) in modules.indexed)
        ReorderableDelayedDragStartListener(
          key: ValueKey(module.id),
          index: index,
          child: Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: card(module),
          ),
        ),
    ],
  );

  Widget _installedTab({bool? adultFilter}) {
    var modules = switch (_modules) {
      final loaded? => _arranged(
        loaded,
        _moving ?? [for (final site in SourceSite.allValues) site.id],
      ),
      null => null,
    };
    // 普通/限制 tab 只看对应分级；已安装 tab 看全部。
    if (modules != null && adultFilter != null) {
      modules = modules.where((m) => m.adult == adultFilter).toList();
    }
    if (modules != null && _query.trim().isNotEmpty) {
      modules = modules
          .where((m) => _matches(m.id, m.name, m.description))
          .toList();
    }
    final enabled = _canInstall;
    final latest = _latestIndexEntries();
    final inBatch = _batchMode && !AppScope.of(context).television;
    Widget card(SourceModule module, {bool dragHandle = false}) =>
        _InstalledCard(
          module: module,
          update: _updateFor(module, latest[module.id]),
          enabled: _store.sourceEnabled(module.id),
          onToggle: _toggleFor(module),
          admin: _store.profile.admin,
          dragHandle: dragHandle,
          batchMode: inBatch,
          selected: _selected.contains(module.id),
          onSelect: inBatch && module.error.isEmpty && SourceSite.isAvailable(module.id)
              ? () => _toggleSelected(module.id)
              : null,
          onDetails: AppScope.of(context).television
              ? () => _menu(module, _updateFor(module, latest[module.id]))
              : () => _details(module),
          onDiagnose: () => _diagnose(module),
          onUpdate: enabled ? () => _installIndexed(latest[module.id]!) : null,
          onUninstall: enabled ? () => _uninstall(module) : null,
        );
    // 批量模式下禁用拖拽排序，改由勾选框接管右上角区域。
    // 普通/限制是过滤子集，排序会破坏全局顺序，故仅在「已安装」全量 tab 可拖拽。
    final sortable =
        adultFilter == null &&
        modules != null &&
        modules.length > 1 &&
        _store.profile.admin &&
        !_store.locked &&
        !inBatch &&
        !AppScope.of(context).television;
    final header = [
      if (_error case final error?) _Note(error),
      if (sortable) const _SortHint(),
      _adultLockTile(),
    ];
    if (sortable) {
      return _reorderable(
        modules,
        header,
        (module) => card(module, dragHandle: true),
      );
    }
    return _list([
      ...header,
      if (modules == null && _error == null)
        const _Loading()
      else if (modules != null && modules.isEmpty)
        const _Note('还没有安装模块。站源以模块的形式提供，可以从百宝袋或手动安装。')
      else if (modules != null)
        for (final module in modules) card(module),
    ], extraBottom: inBatch ? 132 : 0);
  }

  Widget _baibaoTab() {
    // 未通过密码验证：只显示锁定占位，不加载/展示任何插件信息。
    if (!_baibaoUnlocked) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            spacing: 14,
            children: [
              Icon(
                Icons.lock_outline_rounded,
                size: 56,
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
              Text(
                '百宝袋已锁定',
                style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700),
              ),
              Text(
                '请输入密码查看并下载插件',
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 14,
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 4),
              FilledButton.icon(
                onPressed: () => unawaited(_enterBaibao()),
                icon: const Icon(Icons.lock_open_rounded),
                label: const Text('输入密码'),
              ),
            ],
          ),
        ),
      );
    }
    final enabled = _canInstall;
    final installed = {for (final module in _modules ?? const []) module.id};
    // 百宝袋只展示每个插件的最新版本。
    final latest = <String, ModuleIndexEntry>{};
    for (final entry in _baibaoIndex?.entries ?? const <ModuleIndexEntry>[]) {
      final current = latest[entry.id];
      if (current == null ||
          isNewerModuleVersion(entry.version, current.version)) {
        latest[entry.id] = entry;
      }
    }
    final visibility = _baibaoIndex?.visibility ?? const ModuleVisibility();
    // 普通百宝袋码用户只看普通模块；含限制码/超级码/Token 才能看到限制级模块。
    final canSeeAdult = _store.baibaoFullUnlocked;
    final listed = latest.values
        .where(
          (e) => e.adult
              ? (canSeeAdult && visibility.adult)
              : visibility.normal,
        )
        .where((e) => _matches(e.id, e.name, e.description))
        .toList()
        ..sort((a, b) => a.id.compareTo(b.id));
    final entries = [
      for (final entry in listed)
        if (!installed.contains(entry.id)) entry,
    ];
    final warning = _baibaoIndex?.warning ?? '';
    return _list([
      // 管理入口仅对已登录（本机保存有效 Token）的管理员可见。
      // 普通用户输入动态密码进来只看得到常规百宝袋。
      if (_baibaoManagerSignedIn)
        SettingsCard(
          children: [
            SettingsTile(
              icon: Icons.admin_panel_settings_rounded,
              title: tr('管理百宝袋'),
              subtitle: tr('上传、下架模块并管理内容可见性'),
              enabled: enabled,
              onTap: enabled ? () => unawaited(_manageBaibao()) : null,
            ),
          ],
        ),
      if (warning.isNotEmpty) _Note(warning),
      if (enabled && entries.isNotEmpty)
        SettingsCard(
          children: [
            SettingsTile(
              icon: Icons.download_rounded,
              title: '安装全部插件',
              subtitle: '百宝袋里还有 ${entries.length} 个未安装',
              enabled: enabled,
              onTap: enabled ? () => _installAllBaibao(entries) : null,
            ),
          ],
        ),
      if (_baibaoIndexError case final error?)
        _Note(error)
      else if (_baibaoIndex == null)
        const _Loading()
      else if (listed.isEmpty)
        _Note('百宝袋仓库里还没有插件。')
      else if (entries.isEmpty)
        _Note('百宝袋里的插件都已安装。')
      else
        for (final entry in entries)
          _IndexCard(
            entry: entry,
            records: null,
            onInstall: enabled ? () => _installBaibaoIndexed(entry) : null,
          ),
    ]);
  }

  Widget _manualTab() {
    final enabled = _canInstall;
    return _list([
      GroupCard(
        children: [
          SettingsTile(
            title: '选择本地文件',
            enabled: enabled,
            onTap: enabled ? _installFile : null,
          ),
        ],
      ),
      GroupCard(
        children: [
          SettingsTile(
            title: '输入下载地址',
            enabled: enabled,
            onTap: enabled ? _installAddress : null,
          ),
        ],
      ),
    ]);
  }

  Widget? _refreshButton() => switch (_tabs.index) {
    _tabIndexBaibao => BarButton(
      icon: Icons.refresh_rounded,
      tooltip: '刷新',
      onPressed: _baibaoIndex == null && _baibaoIndexError == null
          ? null
          : _loadBaibaoIndex,
    ),
    _ => null,
  };

  Widget _tabBar() => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 4),
    child: TabBar(
      controller: _tabs,
      isScrollable: true,
      tabAlignment: TabAlignment.start,
      labelStyle: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
      unselectedLabelStyle: const TextStyle(
        fontSize: 15,
        fontWeight: FontWeight.w500,
      ),
      tabs: [for (final label in _tabLabels) Tab(text: label)],
    ),
  );

  /// 合并各索引得到每个模块的最新条目：更新比对以「百宝袋」为权威来源，
  /// 旧在线索引里同名模块版本陈旧（如 chaoliu 仍是 1.0.9），
  /// 先载入旧索引兜底，再用百宝袋记录覆盖同 id，避免误报过期更新。
  Map<String, ModuleIndexEntry> _latestIndexEntries() {
    final latest = <String, ModuleIndexEntry>{};
    for (final entry in _index?.entries ?? const <ModuleIndexEntry>[]) {
      final current = latest[entry.id];
      if (current == null ||
          isNewerModuleVersion(entry.version, current.version)) {
        latest[entry.id] = entry;
      }
    }
    for (final entry in (_baibaoUnlocked
        ? _baibaoIndex?.entries
        : null) ?? const <ModuleIndexEntry>[]) {
      final current = latest[entry.id];
      if (current == null ||
          isNewerModuleVersion(entry.version, current.version) ||
          // 同版本时百宝袋优先（它是用户实际安装来源，下载路径也不同）。
          (entry.version == current.version && !current.bundled)) {
        latest[entry.id] = entry;
      }
    }
    return latest;
  }

  /// 已安装模块中所有可更新的条目（与卡片上的「更新」按钮判定一致）。
  List<ModuleIndexEntry> _updatableEntries(
    List<SourceModule> modules,
    Map<String, ModuleIndexEntry> latest,
  ) {
    final result = <ModuleIndexEntry>[];
    for (final module in modules) {
      final update = _updateFor(module, latest[module.id]);
      if (update != null) result.add(update);
    }
    return result;
  }

  /// 点击统计栏「更新」：确认后逐个下载并更新所有可更新的已安装模块。
  Future<void> _updateAll() async {
    if (!_canInstall) return;
    final modules = _modules ?? const <SourceModule>[];
    final updates = _updatableEntries(modules, _latestIndexEntries());
    if (updates.isEmpty) return;
    final accepted = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('更新 ${updates.length} 个模块？'),
        content: const Text('将逐个下载并安装最新版本，已安装模块的数据和设置会保留。'),
        actions: [
          FocusRing(
            radius: 20,
            child: TextButton(
              autofocus: true,
              onPressed: () => Navigator.pop(context, false),
              child: const Text('取消'),
            ),
          ),
          FocusRing(
            radius: 20,
            child: FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('全部更新'),
            ),
          ),
        ],
      ),
    );
    if (accepted != true || !mounted) return;
    // 百宝袋条目必须标记 baibao 才能从百宝袋仓库下载，其余走旧在线索引。
    final baibaoIds = {
      for (final entry
          in (_baibaoUnlocked ? _baibaoIndex?.entries : null) ??
              const <ModuleIndexEntry>[])
        entry.id,
    };
    await _run(() async {
      final repository = _repository;
      final failures = <String>[];
      final notices = <String>[];
      var updated = 0;
      for (final entry in updates) {
        try {
          final warning = await applyModuleInstall(
            repository,
            _store,
            await repository.prepareModule(
              indexed: entry.id,
              bundled: entry.bundled,
              baibao: baibaoIds.contains(entry.id),
            ),
          );
          updated++;
          if (warning != null) notices.add(warning);
        } catch (failure) {
          failures.add('${entry.name}：$failure');
        }
      }
      if (mounted) {
        _show([
          '已更新 $updated 个模块',
          if (failures.isNotEmpty) '${failures.length} 个失败：${failures.join('；')}',
          ...notices,
        ].join('，'));
      }
    });
  }

  /// 顶部标签栏右侧的实时统计：仅统计「已安装」分类。
  /// 数据是 [_modules] 与 [_store] 的派生值，开关/卸载后页面 rebuild 即自动刷新。
  Widget _installedStats() {
    final modules = _modules ?? const <SourceModule>[];
    var started = 0;
    for (final module in modules) {
      if (_store.sourceEnabled(module.id)) started++;
    }
    final updates = _updatableEntries(modules, _latestIndexEntries()).length;
    return _StatsPanel(
      updates: updates,
      onUpdateAll: _canInstall && updates > 0 ? _updateAll : null,
      total: modules.length,
      started: started,
      stopped: modules.length - started,
      admin: _store.profile.admin,
      batchMode: _batchMode,
      canBatch: _tabs.index <= _tabIndexAdult,
      onBatch: _batchMode ? _exitBatch : _enterBatch,
    );
  }

  /// 百宝袋 tab 处于锁定态时隐藏顶部搜索栏（锁定页完整覆盖内容区），
  /// 已安装 / 普通 / 限制 / 手动 tab 的搜索栏不受影响。
  bool get _baibaoSearchHidden =>
      _tabs.index == _tabIndexBaibao && !_baibaoUnlocked;

  Widget _body() => Stack(
    children: [
      Column(
        children: [
          if (_busy) const LinearProgressIndicator(),
          if (!_baibaoSearchHidden) _searchField(),
          Expanded(
            child: TabBarView(
              controller: _tabs,
              children: [
                _installedTab(),
                _installedTab(adultFilter: false),
                _installedTab(adultFilter: true),
                _baibaoTab(),
                _manualTab(),
              ],
            ),
          ),
        ],
      ),
      if (_batchMode && _tabs.index <= _tabIndexAdult) _batchActionBar(),
    ],
  );

  /// 批量模式底部操作栏：已选数量、全选当前/全不选、批量启停与批量卸载。
  Widget _batchActionBar() {
    final colors = Theme.of(context).colorScheme;
    final allSelected =
        _batchSelectable.isNotEmpty &&
        _batchSelectable.every((m) => _selected.contains(m.id));
    final hasSelection = _selected.isNotEmpty;
    Widget action({
      required IconData icon,
      required String label,
      required VoidCallback? onPressed,
      bool destructive = false,
    }) {
      return FilledButton.tonalIcon(
        style: FilledButton.styleFrom(
          visualDensity: VisualDensity.compact,
          padding: const EdgeInsets.symmetric(horizontal: 8),
          foregroundColor: destructive ? colors.error : null,
        ),
        onPressed: onPressed,
        icon: Icon(icon, size: 16),
        label: Text(label, style: const TextStyle(fontSize: 12)),
      );
    }

    return Positioned(
      left: 12,
      right: 12,
      bottom: 12,
      child: Card(
        elevation: 6,
        color: colors.surfaceContainerHigh,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  Text(
                    '已选 ${_selected.length} 个',
                    style: const TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const Spacer(),
                  TextButton(
                    onPressed: _batchSelectable.isEmpty ? null : _selectAllCurrent,
                    child: Text(allSelected ? '全不选' : '全选当前'),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              Row(
                children: [
                  Expanded(
                    child: action(
                      icon: Icons.power_settings_new_rounded,
                      label: '批量启动',
                      onPressed: hasSelection ? () => _batchSetEnabled(true) : null,
                    ),
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: action(
                      icon: Icons.power_off_rounded,
                      label: '批量停止',
                      onPressed: hasSelection ? () => _batchSetEnabled(false) : null,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              SizedBox(
                width: double.infinity,
                child: action(
                  icon: Icons.delete_outline_rounded,
                  label: '批量卸载',
                  destructive: true,
                  onPressed: hasSelection ? _batchUninstall : null,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _content() => switch (_tabs.index) {
    _tabIndexInstalled => _installedTab(),
    _tabIndexNormal => _installedTab(adultFilter: false),
    _tabIndexAdult => _installedTab(adultFilter: true),
    _tabIndexBaibao => _baibaoTab(),
    _ => _manualTab(),
  };

  void _select(int index) => _tabs.index = index;

  bool _matches(String id, String name, [String description = '']) {
    final query = _query.trim().toLowerCase();
    if (query.isEmpty) return true;
    return id.toLowerCase().contains(query) ||
        name.toLowerCase().contains(query) ||
        description.toLowerCase().contains(query);
  }

  /// 百宝袋搜索栏隐藏升级入口（仅百宝袋 tab、点搜索提交生效）：
  /// - 含限制级密码（仅已解锁用户）：升级为含限制级 30 天；
  /// - 超级密码（仅已解锁用户）：升级为含限制级、永久；
  /// - GitHub Token（不限档位，上锁时也可直接登入）：校验仓库写权限后进入
  ///   Token 登录态（解锁含限制级 + 管理入口，不写基础档位）。
  /// 输入框提示只写「输入限制级密码升级」，不暴露超级密码与 Token 入口。
  Future<void> _tryUpgradeBaibao(String input) async {
    if (_tabs.index != _tabIndexBaibao || _baibaoUpgradePending) return;
    final value = input.trim();
    if (value.isEmpty) return;
    final isToken = _looksLikeGithubToken(value);
    // 限制级码/超级密码仅已解锁用户可升级；Token 在上锁状态也可直接登入。
    if (!isToken) {
      if (!_store.baibaoUnlocked) return;
      if (!matchesBaibaoFullPassword(value)) return;
    }
    _baibaoUpgradePending = true;
    try {
      if (isToken) {
        try {
          await _repository.manageVerifyToken(value);
        } catch (failure) {
          _show(tr('Token 验证失败：{0}', [failure]));
          return;
        }
        await saveBaibaoToken(value);
        await _store.setBaibaoTokenUnlocked(true);
        if (!mounted) return;
        _searchController.clear();
        setState(() {
          _query = '';
          _baibaoUnlocked = true;
          _baibaoManagerSignedIn = true;
        });
        if (_baibaoIndex == null) unawaited(_loadBaibaoIndex());
        _show(tr('已登录管理'));
        return;
      }
      if (isSuperPassword(value)) {
        await _store.setBaibaoUnlockedForever();
      } else {
        await _store.setBaibaoFullUnlocked();
      }
      if (!mounted) return;
      _searchController.clear();
      setState(() {
        _query = '';
        _baibaoUnlocked = true;
      });
      if (_baibaoIndex == null) unawaited(_loadBaibaoIndex());
      _show(tr('已解锁限制级模块'));
    } finally {
      _baibaoUpgradePending = false;
    }
  }

  Widget _searchField() => Padding(
    padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
    child: TextField(
      controller: _searchController,
      onChanged: (value) => setState(() => _query = value),
      onSubmitted: (value) {
        if (_tabs.index == _tabIndexBaibao) {
          unawaited(_tryUpgradeBaibao(value));
        }
      },
      textInputAction: TextInputAction.search,
      decoration: InputDecoration(
        hintText: tr(
          _tabs.index == _tabIndexBaibao && _baibaoUnlocked
              ? '搜索百宝袋模块（输入限制级密码升级）'
              : '搜索已安装 / 百宝袋模块',
        ),
        prefixIcon: const Icon(Icons.search_rounded),
        suffixIcon: _query.isEmpty
            ? null
            : IconButton(
                icon: const Icon(Icons.clear_rounded),
                onPressed: () {
                  _searchController.clear();
                  setState(() => _query = '');
                },
              ),
        border: const OutlineInputBorder(),
        isDense: true,
      ),
    ),
  );

  FocusNode? _detailTarget({required bool resume}) {
    final last = _detailScope.focusedChild;
    if (resume && last != null && last.canRequestFocus) return last;
    final first = FocusTraversalGroup.of(
      context,
    ).findFirstFocus(_detailScope, ignoreCurrentFocus: true);
    return first == _detailScope ? null : first;
  }

  KeyEventResult _onGroupsKey(KeyEvent event) {
    if (event is KeyUpEvent ||
        event.logicalKey != LogicalKeyboardKey.arrowRight) {
      return KeyEventResult.ignored;
    }
    final target = _detailTarget(resume: true);
    if (target == null) return KeyEventResult.ignored;
    revealFocus(target);
    return KeyEventResult.handled;
  }

  KeyEventResult _onDetailKey(KeyEvent event) {
    if (event is KeyUpEvent ||
        event.logicalKey != LogicalKeyboardKey.arrowLeft) {
      return KeyEventResult.ignored;
    }
    final focus = FocusManager.instance.primaryFocus;
    if (focus != null && focus.focusInDirection(TraversalDirection.left)) {
      return KeyEventResult.handled;
    }
    revealFocus(_groupFocus[_tabs.index]);
    return KeyEventResult.handled;
  }

  Widget _groupList() => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Padding(
        padding: const EdgeInsets.fromLTRB(televisionInset, 27, 12, 0),
        child: SizedBox(
          height: 48,
          child: Align(
            alignment: Alignment.centerLeft,
            child: Padding(
              padding: const EdgeInsets.only(left: 8),
              child: Text(
                '模块',
                style: Theme.of(context).textTheme.headlineSmall?.copyWith(
                  fontSize: 22,
                  fontWeight: FontWeight.w800,
                ),
              ),
            ),
          ),
        ),
      ),
      Expanded(
        child: ScrollConfiguration(
          behavior: ScrollConfiguration.of(context).copyWith(scrollbars: false),
          child: ListView(
            padding: const EdgeInsets.fromLTRB(televisionInset, 4, 16, 27),
            children: [
              for (final (index, label) in _tabLabels.indexed)
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: SettingsGroupItem(
                    label: label,
                    selected: index == _tabs.index,
                    focusNode: _groupFocus[index],
                    autofocus: index == _tabs.index,
                    onTap: () => _select(index),
                    onFocus: () => _select(index),
                  ),
                ),
            ],
          ),
        ),
      ),
    ],
  );

  Widget _detail() => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Padding(
        padding: const EdgeInsets.fromLTRB(24, 27, televisionInset, 0),
        child: SizedBox(
          height: 48,
          child: Row(
            children: [
              Expanded(
                child: Semantics(
                  header: true,
                  child: Text(
                    _tabLabels[_tabs.index],
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.titleLarge?.copyWith(
                      fontSize: 22,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
              ),
              ?_refreshButton(),
            ],
          ),
        ),
      ),
      if (_busy) const LinearProgressIndicator(),
      if (!_baibaoSearchHidden) _searchField(),
      Expanded(
        child: KeyedSubtree(key: ValueKey(_tabs.index), child: _content()),
      ),
    ],
  );

  Widget _television() => PopScope(
    canPop: !_detailFocused,
    onPopInvokedWithResult: (didPop, _) {
      if (!didPop) revealFocus(_groupFocus[_tabs.index]);
    },
    child: Scaffold(
      body: SafeArea(
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SizedBox(
              width: 280,
              child: Focus(
                canRequestFocus: false,
                skipTraversal: true,
                onKeyEvent: (_, event) => _onGroupsKey(event),
                child: FocusScope(node: _groupsScope, child: _groupList()),
              ),
            ),
            Expanded(
              child: Focus(
                canRequestFocus: false,
                skipTraversal: true,
                onFocusChange: (focused) =>
                    setState(() => _detailFocused = focused),
                onKeyEvent: (_, event) => _onDetailKey(event),
                child: FocusScope(node: _detailScope, child: _detail()),
              ),
            ),
          ],
        ),
      ),
    ),
  );

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: _store,
    builder: (context, _) => _store.adultLocked && _store.hasAdultSources
        ? _lockedPage()
        : AppScope.of(context).television
        ? _television()
        : Scaffold(
            appBar: AppBar(
              title: const Text('模块'),
              actions: [
                _installedStats(),
                ?_refreshButton(),
                const SizedBox(width: 8),
              ],
              bottom: PreferredSize(
                preferredSize: const Size.fromHeight(48),
                child: _tabBar(),
              ),
            ),
            body: _body(),
          ),
  );

  /// 锁定态占位：不显示片源列表，提供 Face ID 解锁入口。
  Widget _lockedPage() => Scaffold(
    appBar: AppBar(title: const Text('模块')),
    body: Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          spacing: 14,
          children: [
            Icon(
              Icons.lock_outline_rounded,
              size: 56,
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
            const Text(
              '限制级片源已锁定',
              style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700),
            ),
            Text(
              '每次启动后需通过身份验证才会显示限制级片源',
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 14,
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 4),
            FilledButton.icon(
              onPressed: _unlockAdult,
              icon: const Icon(Icons.face_rounded),
              label: const Text('用 Face ID 解锁'),
            ),
          ],
        ),
      ),
    ),
  );

  Future<void> _unlockAdult() async {
    final ok = await BiometricAuth.authenticate('解锁已隐藏的限制级片源');
    if (ok && mounted) _store.unlockAdult();
  }

  Future<void> _toggleAdultLock(bool enable) async {
    if (enable) {
      // 打开锁：先验证身份，验证通过才开启；开启后本会话保持解锁。
      if (!await BiometricAuth.authenticate('开启隐藏片源锁')) return;
      await _store.setAdultLockEnabled(true);
      _store.unlockAdult();
    } else {
      // 关闭锁：锁定态需先验证，解锁态直接关闭；关闭后恢复解锁。
      if (_store.adultLocked && !await BiometricAuth.authenticate('关闭隐藏片源锁')) {
        return;
      }
      await _store.setAdultLockEnabled(false);
      _store.unlockAdult();
    }
  }

  Widget _adultLockTile() => SettingsCard(
    children: [
      SwitchTile(
        title: '隐藏片源锁（Face ID）',
        subtitle: '每次启动后需验证才显示限制级片源',
        value: _store.adultLockEnabled,
        onChanged: _toggleAdultLock,
      ),
    ],
  );
}

/// 模块卡片里的一行信息：始终只占一行，内容过长时用「更多」展开全文，
/// 让所有卡片保持统一、紧凑的高度。
class _CompactLine extends StatelessWidget {
  const _CompactLine(this.text, {this.color});

  final String text;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final style = DefaultTextStyle.of(context).style.copyWith(color: color);
    return LayoutBuilder(
      builder: (context, constraints) {
        final painter = TextPainter(
          text: TextSpan(text: text, style: style),
          maxLines: 1,
          textDirection: Directionality.of(context),
          textScaler: MediaQuery.textScalerOf(context),
        )..layout(maxWidth: (constraints.maxWidth - 44).clamp(0.0, double.infinity));
        final expandable = painter.didExceedMaxLines || text.contains('\n');
        painter.dispose();

        final label = Text(
          text.replaceAll('\n', ' '),
          style: style,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        );
        if (!expandable) return label;

        return FocusRing(
          radius: 8,
          scale: 1,
          child: InkWell(
            focusColor: Colors.transparent,
            borderRadius: BorderRadius.circular(8),
            onTap: () => showDialog<void>(
              context: context,
              builder: (_) => _FullTextDialog(text),
            ),
            child: Row(
              children: [
                Expanded(child: label),
                const SizedBox(width: 4),
                Text(
                  '更多',
                  style: style.copyWith(
                    color: theme.colorScheme.primary,
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

class _ModuleCard extends StatelessWidget {
  const _ModuleCard({
    required this.name,
    required this.adult,
    required this.version,
    required this.id,
    required this.body,
    this.trailing,
    this.leading = const [],
    this.actions = const [],
    this.onTap,
    this.dragHandle = false,
  });
  final String name;
  final bool adult;
  final String version;
  final String id;
  final List<Widget> body;
  final Widget? trailing;
  final List<Widget> leading;
  final List<Widget> actions;
  final VoidCallback? onTap;
  final bool dragHandle;

  void _reveal(BuildContext context) {
    final box = context.findRenderObject();
    if (box is RenderBox && box.hasSize) {
      box.showOnScreen(rect: (Offset.zero & box.size).inflate(16));
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final television = AppScope.of(context).television;
    final meta = theme.textTheme.bodySmall?.copyWith(
      color: theme.colorScheme.onSurfaceVariant,
      height: 1.35,
    );
    final footer = leading.isNotEmpty || actions.isNotEmpty;
    final bottom = footer ? 8.0 : 10.0;
    final details = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        DefaultTextStyle.merge(
          style: theme.textTheme.titleMedium?.copyWith(fontSize: 18),
          child: _ModuleTitle(name, adult: adult),
        ),
        const SizedBox(height: 1),
        Text(
          '版本：${version.isEmpty ? '未标注' : version}  ·  标识：$id',
          style: meta,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
        if (body.isNotEmpty) ...[const SizedBox(height: 3), ...body],
      ],
    );
    final header = television
        ? Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(child: _televisionDetails(details, bottom)),
              if (trailing case final trailing?)
                Padding(
                  padding: const EdgeInsets.fromLTRB(0, 14, 12, 0),
                  child: trailing,
                ),
            ],
          )
        : Padding(
            padding: EdgeInsets.fromLTRB(18, 10, 12, bottom),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (dragHandle)
                  Padding(
                    padding: const EdgeInsets.only(top: 3, right: 8),
                    child: Icon(
                      Icons.drag_handle_rounded,
                      size: 22,
                      color: theme.colorScheme.onSurfaceVariant.withValues(
                        alpha: 0.55,
                      ),
                    ),
                  ),
                Expanded(child: details),
                ?trailing,
              ],
            ),
          );
    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onFocusChange: (focused) {
        if (focused && television) _reveal(context);
      },
      child: GroupCard(
        children: [
          InkWell(
            onTap: television ? null : onTap,
            child: Column(
              children: [
                header,
                if (footer) ...[
                  Divider(
                    height: 1,
                    indent: 18,
                    endIndent: 18,
                    color: theme.colorScheme.outlineVariant.withValues(
                      alpha: 0.6,
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(12, 6, 12, 8),
                    child: Row(
                      spacing: 8,
                      children: [...leading, const Spacer(), ...actions],
                    ),
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _televisionDetails(Widget details, double bottom) {
    final padded = Padding(
      padding: EdgeInsets.fromLTRB(18, 10, 12, bottom),
      child: details,
    );
    final tap = onTap;
    if (tap == null) return padded;
    return TileFocus(
      builder: (focusNode) =>
          InkWell(focusNode: focusNode, onTap: tap, child: padded),
    );
  }
}

ButtonStyle _cardButton(ColorScheme colors, {bool primary = false}) =>
    FilledButton.styleFrom(
      visualDensity: VisualDensity.compact,
      padding: const EdgeInsets.symmetric(horizontal: 14),
      backgroundColor: primary ? colors.primaryContainer : null,
      foregroundColor: primary ? colors.onPrimaryContainer : null,
    );

/// 模块卡片上的「诊断」按钮：仅在该模块已登录时显示。
/// 未登录的模块诊断数据为空，显示按钮没有意义，故渲染为零尺寸占位，不撑大卡片。
class _DiagnoseButton extends StatefulWidget {
  const _DiagnoseButton({
    required this.source,
    required this.onPressed,
    required this.style,
  });
  final String source;
  final VoidCallback onPressed;
  final ButtonStyle? style;

  @override
  State<_DiagnoseButton> createState() => _DiagnoseButtonState();
}

class _DiagnoseButtonState extends State<_DiagnoseButton> {
  AppRepository get _repository => AppScope.of(context).repository;
  bool _loggedIn = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _load());
  }

  Future<void> _load() async {
    final source = widget.source;
    final account = await _repository
        .sourceAccount(source)
        .catchError((_) => const SourceAccount());
    if (mounted && widget.source == source && account.loggedIn) {
      setState(() => _loggedIn = true);
    }
  }

  @override
  Widget build(BuildContext context) => _loggedIn
      ? FocusRing(
          radius: 20,
          child: FilledButton.tonalIcon(
            style: widget.style,
            onPressed: widget.onPressed,
            icon: const Icon(Icons.monitor_heart_outlined),
            label: const Text('诊断'),
          ),
        )
      : const SizedBox.shrink();
}

class _InstalledCard extends StatelessWidget {
  const _InstalledCard({
    required this.module,
    required this.update,
    required this.enabled,
    required this.onToggle,
    required this.admin,
    required this.onDetails,
    required this.onDiagnose,
    required this.onUpdate,
    required this.onUninstall,
    this.dragHandle = false,
    this.batchMode = false,
    this.selected = false,
    this.onSelect,
  });
  final SourceModule module;
  final ModuleIndexEntry? update;
  final bool enabled;
  final ValueChanged<bool>? onToggle;
  final bool admin;
  final VoidCallback onDetails;
  final VoidCallback onDiagnose;
  final VoidCallback? onUpdate;
  final VoidCallback? onUninstall;
  final bool dragHandle;
  final bool batchMode;
  final bool selected;
  final VoidCallback? onSelect;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final television = AppScope.of(context).television;
    final card = _ModuleCard(
      name: module.name,
      adult: module.adult,
      version: module.version,
      id: module.id,
      dragHandle: dragHandle,
      body: [
        if (module.error.isNotEmpty)
          _CompactLine(module.error, color: colors.error)
        else ...[
          if (module.description.isNotEmpty)
            _CompactLine(module.description),
          if (update case final update?)
            _CompactLine(
              '可更新到 ${update.version}',
              color: colors.primary,
            ),
        ],
      ],
      trailing: television
          ? null
          : batchMode
          ? FocusRing(
              radius: 20,
              child: Checkbox(
                value: selected,
                onChanged: onSelect == null ? null : (_) => onSelect!(),
              ),
            )
          : FocusRing(
              radius: 20,
              child: Switch(value: enabled, onChanged: onToggle),
            ),
      onTap: batchMode ? (onSelect ?? onDetails) : onDetails,
      leading: [
        if (!television && _accountAvailable(module.id))
          SourceAccountButton(source: module.id, admin: admin, style: _cardButton(colors)),
      ],
      actions: television || batchMode
          ? const []
          : [
              // 诊断按钮紧贴卸载按钮左边，与卸载按钮同样大小。
              // 仅「已登录」的模块才显示——未登录时诊断数据为空，显示无意义。
              _DiagnoseButton(
                source: module.id,
                onPressed: onDiagnose,
                style: _cardButton(colors),
              ),
              if (update != null) ...[
                FocusRing(
                  radius: 20,
                  child: FilledButton.tonalIcon(
                    style: _cardButton(colors, primary: true),
                    onPressed: onUpdate,
                    icon: const Icon(Icons.cloud_upload_outlined),
                    label: const Text('更新'),
                  ),
                ),
                FocusRing(
                  radius: 20,
                  child: IconButton.filledTonal(
                    visualDensity: VisualDensity.compact,
                    tooltip: '卸载',
                    onPressed: onUninstall,
                    icon: const Icon(Icons.delete_outline_rounded),
                  ),
                ),
              ] else
                FocusRing(
                  radius: 20,
                  child: FilledButton.tonalIcon(
                    style: _cardButton(colors),
                    onPressed: onUninstall,
                    icon: const Icon(Icons.delete_outline_rounded),
                    label: const Text('卸载'),
                  ),
                ),
            ],
    );
    return television && !enabled ? Opacity(opacity: 0.4, child: card) : card;
  }
}

class _IndexCard extends StatelessWidget {
  const _IndexCard({
    required this.entry,
    required this.records,
    required this.onInstall,
  });
  final ModuleIndexEntry entry;
  final String? records;
  final VoidCallback? onInstall;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return _ModuleCard(
      name: entry.name,
      adult: entry.adult,
      version: entry.version,
      id: entry.id,
      body: [
        if (entry.description.isNotEmpty) _CompactLine(entry.description),
        if (records != null)
          _CompactLine('待恢复：$records', color: colors.primary),
      ],
      trailing: FocusRing(
        radius: 20,
        child: FilledButton.tonalIcon(
          style: _cardButton(colors, primary: true),
          onPressed: onInstall,
          icon: const Icon(Icons.download_rounded),
          label: const Text('安装'),
        ),
      ),
    );
  }
}

class _ModuleTitle extends StatelessWidget {
  const _ModuleTitle(this.text, {required this.adult});
  final String text;
  final bool adult;

  @override
  Widget build(BuildContext context) {
    if (!adult) return Text(text);
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return Row(
      spacing: 8,
      children: [
        Flexible(child: Text(text)),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
          decoration: BoxDecoration(
            color: colors.errorContainer,
            borderRadius: BorderRadius.circular(6),
          ),
          child: Text(
            '限制级',
            style: theme.textTheme.labelSmall?.copyWith(
              color: colors.onErrorContainer,
              fontWeight: FontWeight.w600,
            ),
          ),
        ),
      ],
    );
  }
}

List<(String, String, int)> _moduleFacts(
  SourceModule module, {
  required bool install,
}) {
  final version = module.version.isEmpty ? '未标注' : module.version;
  return [
    (
      '版本',
      install && module.installed
          ? '${module.previous.isEmpty ? '未标注' : module.previous} → $version'
          : version,
      1,
    ),
    ('标识', module.id, 1),
    ('内容分级', module.adult ? '限制级' : '非限制级', 1),
    ('可访问的域名', module.hosts.isEmpty ? '无' : module.hosts.join('\n'), 1),
    (
      '提供的功能',
      [
        '目录、详情和播放',
        for (final name in module.capabilities)
          moduleCapabilityNames[name] ?? name,
      ].join('、'),
      2,
    ),
  ];
}

/// 模块诊断弹窗：读取模块写入账号配置 hint 里的抓取诊断（以【开头的行）。
/// 任何模块都能打开；没有诊断数据（未登录/未抓取过）时给出明确提示。
class _DiagnosisDialog extends StatefulWidget {
  const _DiagnosisDialog({
    required this.source,
    required this.name,
    required this.repository,
  });
  final String source;
  final String name;
  final AppRepository repository;

  @override
  State<_DiagnosisDialog> createState() => _DiagnosisDialogState();
}

class _DiagnosisDialogState extends State<_DiagnosisDialog> {
  final _lines = <String>[];
  var _loaded = false;
  var _loggedIn = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final source = widget.source;
    try {
      final account = await widget.repository.sourceAccount(source);
      if (!mounted) return;
      _loggedIn = account.loggedIn;
      _lines.addAll(
        account.hint
            .split('\n')
            .map((line) => line.trim())
            .where((line) => line.startsWith('【')),
      );
    } catch (_) {
      // 模块不提供账号配置时，下面按「无诊断」展示。
    }
    if (mounted) setState(() => _loaded = true);
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final label = Theme.of(context).textTheme.labelLarge;
    return AlertDialog(
      title: Text('${widget.name} · 诊断'),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 560),
        child: SizedBox(
          width: double.maxFinite,
          child: SingleChildScrollView(
            child: !_loaded
                ? const Padding(
                    padding: EdgeInsets.symmetric(vertical: 24),
                    child: Center(child: CircularProgressIndicator()),
                  )
                : Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    spacing: 8,
                    children: [
                      Row(
                        children: [
                          Icon(
                            _loggedIn
                                ? Icons.check_circle_outline
                                : Icons.info_outline,
                            size: 16,
                            color: _loggedIn
                                ? colors.primary
                                : colors.onSurfaceVariant,
                          ),
                          const SizedBox(width: 6),
                          Text(
                            _loggedIn ? '账号状态：已登录' : '账号状态：未登录',
                            style: label,
                          ),
                        ],
                      ),
                      if (_lines.isEmpty)
                        Padding(
                          padding: const EdgeInsets.only(top: 4),
                          child: Text(
                            '暂无抓取诊断。登录站源并浏览一次后，诊断信息会出现在这里。',
                            style: TextStyle(color: colors.onSurfaceVariant),
                          ),
                        )
                      else
                        for (final line in _lines)
                          Padding(
                            padding: const EdgeInsets.only(top: 6),
                            child: _FoldedText(line, maxLines: 3),
                          ),
                    ],
                  ),
          ),
        ),
      ),
      actions: [
        FocusRing(
          radius: 20,
          child: TextButton(
            autofocus: true,
            onPressed: () => Navigator.pop(context),
            child: const Text('关闭'),
          ),
        ),
      ],
    );
  }
}

class _ModuleFact extends StatelessWidget {
  const _ModuleFact(this.title, this.body);
  final String title;
  final String body;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(top: 12),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: 4,
      children: [
        Text(title, style: Theme.of(context).textTheme.labelLarge),
        Text(body),
      ],
    ),
  );
}

class _ModuleDetails extends StatelessWidget {
  const _ModuleDetails({
    required this.module,
    required this.install,
    this.notes = const [],
  });
  final SourceModule module;
  final bool install;
  final List<Widget> notes;

  @override
  Widget build(BuildContext context) {
    final television = AppScope.of(context).television;
    final label = Theme.of(context).textTheme.labelLarge;
    final facts = _moduleFacts(module, install: install);
    final content = SingleChildScrollView(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: television ? 4 : 0,
        children: [
          ...notes,
          if (module.description.isNotEmpty)
            television
                ? _FoldedText(module.description, maxLines: 3)
                : Text(module.description),
          if (television)
            Padding(
              padding: const EdgeInsets.only(top: 12),
              child: Table(
                columnWidths: const {0: IntrinsicColumnWidth()},
                defaultVerticalAlignment: TableCellVerticalAlignment.baseline,
                textBaseline: TextBaseline.alphabetic,
                children: [
                  for (final (title, body, lines) in facts)
                    TableRow(
                      children: [
                        Padding(
                          padding: const EdgeInsets.only(right: 24, bottom: 12),
                          child: Text(title, style: label),
                        ),
                        Padding(
                          padding: const EdgeInsets.only(bottom: 12),
                          child: _FoldedText(
                            body,
                            maxLines: lines,
                            list: body.contains('\n'),
                          ),
                        ),
                      ],
                    ),
                ],
              ),
            )
          else
            for (final (title, body, _) in facts) _ModuleFact(title, body),
        ],
      ),
    );
    return television ? SizedBox(width: 600, child: content) : content;
  }
}

class _FoldedText extends StatelessWidget {
  const _FoldedText(this.text, {required this.maxLines, this.list = false});
  final String text;
  final int maxLines;
  final bool list;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final items = list ? text.split('\n') : [text];
      final shown = items.first;
      final suffix = items.length > 1 ? ' +${items.length - 1}' : null;
      final painter = TextPainter(
        text: TextSpan(text: shown, style: DefaultTextStyle.of(context).style),
        maxLines: maxLines,
        textDirection: Directionality.of(context),
        textScaler: MediaQuery.textScalerOf(context),
      )..layout(maxWidth: constraints.maxWidth);
      final folded = suffix != null || painter.didExceedMaxLines;
      painter.dispose();
      final label = Text(
        shown,
        maxLines: maxLines,
        overflow: TextOverflow.ellipsis,
      );
      final content = suffix == null
          ? label
          : Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Flexible(child: label),
                Text(suffix),
              ],
            );
      if (!folded) return content;
      return FocusRing(
        radius: 8,
        scale: 1,
        child: InkWell(
          focusColor: Colors.transparent,
          borderRadius: BorderRadius.circular(8),
          onTap: () => showDialog<void>(
            context: context,
            builder: (_) => _FullTextDialog(text),
          ),
          child: content,
        ),
      );
    },
  );
}

class _FullTextDialog extends StatefulWidget {
  const _FullTextDialog(this.text);
  final String text;

  @override
  State<_FullTextDialog> createState() => _FullTextDialogState();
}

class _FullTextDialogState extends State<_FullTextDialog> {
  final _scroll = ScrollController();

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  KeyEventResult _onKey(KeyEvent event) {
    final step = switch (event.logicalKey) {
      LogicalKeyboardKey.arrowUp => -120.0,
      LogicalKeyboardKey.arrowDown => 120.0,
      _ => null,
    };
    if (event is KeyUpEvent || step == null || !_scroll.hasClients) {
      return KeyEventResult.ignored;
    }
    final position = _scroll.position;
    _scroll.animateTo(
      (position.pixels + step).clamp(0, position.maxScrollExtent),
      duration: const Duration(milliseconds: 150),
      curve: Curves.easeOut,
    );
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    content: ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 600),
      child: SizedBox(
        width: double.maxFinite,
        child: Focus(
          autofocus: true,
          onKeyEvent: (_, event) => _onKey(event),
          child: SingleChildScrollView(
            controller: _scroll,
            child: Text(widget.text),
          ),
        ),
      ),
    ),
  );
}

class _ModuleDialog extends StatelessWidget {
  const _ModuleDialog({required this.module, required this.install});
  final SourceModule module;
  final bool install;

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(
      !install
          ? module.name
          : module.installed
          ? '更新 ${module.name}？'
          : '安装 ${module.name}？',
    ),
    content: _ModuleDetails(module: module, install: install),
    actions: [
      if (install) ...[
        FocusRing(
          radius: 20,
          child: TextButton(
            autofocus: true,
            onPressed: () => Navigator.pop(context, false),
            child: const Text('取消'),
          ),
        ),
        FocusRing(
          radius: 20,
          child: FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(module.installed ? '更新' : '安装'),
          ),
        ),
      ] else
        FocusRing(
          radius: 20,
          child: TextButton(
            autofocus: true,
            onPressed: () => Navigator.pop(context),
            child: const Text('关闭'),
          ),
        ),
    ],
  );
}

class _ModuleMenu extends StatelessWidget {
  const _ModuleMenu({
    required this.module,
    required this.update,
    required this.enabled,
    required this.onToggle,
    required this.admin,
    required this.onUpdate,
    required this.onUninstall,
  });
  final SourceModule module;
  final ModuleIndexEntry? update;
  final bool enabled;
  final ValueChanged<bool>? onToggle;
  final bool admin;
  final VoidCallback? onUpdate;
  final VoidCallback? onUninstall;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final toggle = onToggle;
    return AlertDialog(
      title: Text(module.name),
      content: _ModuleDetails(
        module: module,
        install: false,
        notes: [
          if (module.error.isNotEmpty)
            Text(module.error, style: TextStyle(color: colors.error)),
          if (update case final update?)
            Text(
              '可更新到 ${update.version}',
              style: TextStyle(color: colors.primary),
            ),
        ],
      ),
      actions: [
        if (_accountAvailable(module.id))
          SourceAccountButton(source: module.id, admin: admin),
        if (update != null)
          FocusRing(
            radius: 20,
            child: FilledButton.tonalIcon(
              onPressed: onUpdate,
              icon: const Icon(Icons.cloud_upload_outlined),
              label: const Text('更新'),
            ),
          ),
        FocusRing(
          radius: 20,
          child: FilledButton.tonalIcon(
            autofocus: toggle == null,
            onPressed: onUninstall,
            icon: const Icon(Icons.delete_outline_rounded),
            label: const Text('卸载'),
          ),
        ),
        FocusRing(
          radius: 20,
          child: FilledButton.tonalIcon(
            autofocus: true,
            onPressed: toggle == null ? null : () => toggle(!enabled),
            icon: Icon(
              enabled
                  ? Icons.block_rounded
                  : Icons.check_circle_outline_rounded,
            ),
            label: Text(enabled ? '禁用' : '启用'),
          ),
        ),
      ],
    );
  }
}

class _AddressDialog extends StatefulWidget {
  const _AddressDialog();

  @override
  State<_AddressDialog> createState() => _AddressDialogState();
}

class _AddressDialogState extends State<_AddressDialog> {
  final _controller = TextEditingController();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _submit() => Navigator.pop(context, _controller.text.trim());

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('从地址安装'),
    content: FormTextField(
      controller: _controller,
      autofocus: true,
      multiline: true,
      decoration: const InputDecoration(
        hintText: '每行一个下载地址，或逗号分隔\nhttps://…/module.zip',
      ),
    ),
    actions: [
      FocusRing(
        radius: 20,
        child: TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('取消'),
        ),
      ),
      FocusRing(
        radius: 20,
        child: FilledButton(onPressed: _submit, child: const Text('下一步')),
      ),
    ],
  );
}

class _Loading extends StatelessWidget {
  const _Loading();

  @override
  Widget build(BuildContext context) => const Padding(
    padding: EdgeInsets.all(24),
    child: Center(child: CircularProgressIndicator()),
  );
}

class _SortHint extends StatelessWidget {
  const _SortHint();

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          color: colors.secondaryContainer.withValues(alpha: 0.5),
          borderRadius: BorderRadius.circular(12),
        ),
        child: Row(
          children: [
            Icon(
              Icons.swap_vert_rounded,
              size: 18,
              color: colors.onSecondaryContainer,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                '长按卡片拖动即可调整片源标签顺序，并同步首页上方标签与数据源诊断的顺序。',
                style: TextStyle(
                  fontSize: 12,
                  height: 1.4,
                  color: colors.onSecondaryContainer,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _Note extends StatelessWidget {
  const _Note(this.text);
  final String text;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 16),
    child: Text(
      text,
      style: Theme.of(context).textTheme.bodyMedium?.copyWith(
        color: Theme.of(context).colorScheme.onSurfaceVariant,
        height: 1.6,
      ),
    ),
  );
}

/// 已安装模块的实时统计面板：总数 / 已启动 / 未启动，附带批量入口开关。
class _StatsPanel extends StatelessWidget {
  const _StatsPanel({
    required this.updates,
    required this.onUpdateAll,
    required this.total,
    required this.started,
    required this.stopped,
    required this.admin,
    required this.batchMode,
    required this.canBatch,
    required this.onBatch,
  });
  final int updates;
  // 可更新模块数为 0 / 无权限 / 忙碌时为 null，点击不生效。
  final VoidCallback? onUpdateAll;
  final int total;
  final int started;
  final int stopped;
  final bool admin;
  final bool batchMode;
  // 仅在「已安装」tab 显示批量入口；其他 tab 隐藏按钮与分隔线。
  final bool canBatch;
  final VoidCallback onBatch;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final figure = theme.textTheme.titleMedium?.copyWith(
      fontSize: 16,
      fontWeight: FontWeight.w800,
      height: 1.1,
    );
    final caption = theme.textTheme.labelSmall?.copyWith(
      fontSize: 10,
      color: colors.onSurfaceVariant,
      height: 1.2,
    );
    Widget cell(int value, String label, Color color) => Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        Text('$value', style: figure?.copyWith(color: color)),
        const SizedBox(height: 1),
        Text(label, style: caption),
      ],
    );
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
        decoration: BoxDecoration(
          color: colors.secondaryContainer.withValues(alpha: 0.6),
          borderRadius: BorderRadius.circular(12),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            // 更新入口：显示当前可更新模块数，点击更新全部可更新模块。
            Tooltip(
              message: updates == 0
                  ? '暂无可更新模块'
                  : !admin
                  ? '需要管理员权限'
                  : onUpdateAll == null
                  ? '当前不可操作'
                  : '更新全部模块',
              child: InkWell(
                onTap: onUpdateAll,
                borderRadius: BorderRadius.circular(8),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 2,
                    vertical: 1,
                  ),
                  child: cell(
                    updates,
                    '更新',
                    onUpdateAll != null
                        ? colors.primary
                        : colors.onSurfaceVariant,
                  ),
                ),
              ),
            ),
            _divider(colors),
            cell(total, '已安装', colors.primary),
            _divider(colors),
            cell(started, '已启动', colors.tertiary),
            _divider(colors),
            cell(stopped, '未启动', colors.onSurfaceVariant),
            // 批量入口仅「已安装」tab 可用：清单图标进入批量，批量中变对勾退出。
            if (canBatch) ...[
              _divider(colors),
              Tooltip(
                message: !admin
                    ? '需要管理员权限'
                    : batchMode
                    ? '完成批量'
                    : '批量操作',
                child: SizedBox(
                  width: 34,
                  child: IconButton(
                    icon: Icon(
                      batchMode
                          ? Icons.check_rounded
                          : Icons.checklist_rounded,
                      size: 18,
                    ),
                    color: batchMode ? colors.primary : colors.tertiary,
                    disabledColor: colors.onSurfaceVariant.withValues(
                      alpha: 0.35,
                    ),
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints.tightFor(
                      width: 34,
                      height: 34,
                    ),
                    onPressed: admin ? onBatch : null,
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _divider(ColorScheme colors) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 8),
    child: SizedBox(
      height: 22,
      child: VerticalDivider(
        width: 1,
        thickness: 1,
        color: colors.outlineVariant.withValues(alpha: 0.7),
      ),
    ),
  );
}


bool _accountAvailable(String source) {
  final site = SourceSite.byId(source);
  return site.available && site.account;
}
