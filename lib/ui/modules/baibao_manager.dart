import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../app_language.dart';
import '../../core_bridge.dart';
import '../../dynamic_password.dart';
import '../../source_modules.dart';
import '../widgets/focus_ring.dart';
import '../widgets/form_text_field.dart';
import '../widgets/group_card.dart';

/// 百宝袋管理 Token 的本地持久化 key。管理面板与百宝袋页共用同一份 Token。
const baibaoTokenKey = 'baibao.github.token';

Future<SharedPreferences> _baibaoPrefs() => SharedPreferences.getInstance();

/// 读取已保存的管理 Token；没有或读取失败返回空串。
Future<String> loadBaibaoToken() async {
  try {
    return (await _baibaoPrefs()).getString(baibaoTokenKey)?.trim() ?? '';
  } catch (_) {
    return '';
  }
}

/// 保存管理 Token；传空串即清除。
Future<void> saveBaibaoToken(String token) async {
  try {
    final prefs = await _baibaoPrefs();
    final value = token.trim();
    if (value.isEmpty) {
      await prefs.remove(baibaoTokenKey);
    } else {
      await prefs.setString(baibaoTokenKey, value);
    }
  } catch (_) {}
}

Future<void> clearBaibaoToken() => saveBaibaoToken('');

Future<bool?> showBaibaoManager(
  BuildContext context, {
  required AppRepository repository,
  required ModuleStore index,
  Set<String> installedIds = const {},
  List<SourceModule> installedModules = const [],
}) =>
    showDialog<bool>(
      context: context,
      builder: (_) => _BaibaoManager(
        repository: repository,
        index: index,
        installedIds: installedIds,
        installedModules: installedModules,
      ),
    );

class _BaibaoManager extends StatefulWidget {
  const _BaibaoManager({
    required this.repository,
    required this.index,
    required this.installedIds,
    required this.installedModules,
  });
  final AppRepository repository;
  final ModuleStore index;
  final Set<String> installedIds;
  final List<SourceModule> installedModules;

  @override
  State<_BaibaoManager> createState() => _BaibaoManagerState();
}

class _BaibaoManagerState extends State<_BaibaoManager> {
  final _token = TextEditingController();
  final _uploadToken = TextEditingController();
  final _removeToken = TextEditingController();
  String? _login;
  String? _error;
  bool _busy = false;
  // 正在从本地恢复并静默验证 Token；此期间不闪现登录界面。
  bool _restoring = true;
  String? _removeId;
  // 已下架模块（仓库文件还在、索引里没有），供管理页一键恢复上架。
  List<Map<String, dynamic>> _removed = const [];
  bool _loadingRemoved = false;
  String? _removedError;
  int _removedRequest = 0;
  // 本次会话是否改动过索引；关闭窗口时回传父页面，让它刷新百宝袋列表。
  bool _dirty = false;
  // 全局分类可见性：控制所有用户在百宝袋能看到哪些分类的模块。
  late ModuleVisibility _visibility = widget.index.visibility;

  // 每个 id 只保留最高版本，供下架下拉选择。操作成功后就地刷新，不再关闭窗口。
  late List<ModuleIndexEntry> _modules = _rebuildModules(widget.index.entries);

  List<ModuleIndexEntry> _rebuildModules(Iterable<ModuleIndexEntry> entries) {
    final latest = <String, ModuleIndexEntry>{};
    for (final entry in entries) {
      final current = latest[entry.id];
      if (current == null || isNewerModuleVersion(entry.version, current.version)) {
        latest[entry.id] = entry;
      }
    }
    return latest.values.toList()..sort((a, b) => a.id.compareTo(b.id));
  }

  /// 当前 visibility 下百宝袋实际显示的模块数（每个 id 取最新版本后按分类过滤）。
  /// 依赖 _modules 与 _visibility，二者每次操作都会 setState，因此计数实时更新。
  int get _visibleModuleCount => _modules
      .where((m) => m.adult ? _visibility.adult : _visibility.normal)
      .length;

  /// 用写操作返回的「最新索引快照」就地刷新模块列表与可见性。
  /// 快照来自刚写回 GitHub 的索引，绕开 raw CDN 的缓存延迟，保证新上传的模块当场可见。
  void _applyIndexSnapshot(Map<String, dynamic> result) {
    if (!mounted) return;
    final rows = result['modules'];
    final vis = result['visibility'];
    setState(() {
      _dirty = true;
      if (rows is List) {
        final entries = <ModuleIndexEntry>[];
        for (final row in rows) {
          if (row is Map) {
            entries.add(ModuleIndexEntry.fromJson(Map<String, dynamic>.from(row)));
          }
        }
        _modules = _rebuildModules(entries);
      }
      if (vis is Map) {
        _visibility = ModuleVisibility.fromJson(Map<String, dynamic>.from(vis));
      }
      // 下架/删除后，已选中的模块可能已不存在，清空选择。
      if (_removeId != null && !_modules.any((m) => m.id == _removeId)) {
        _removeId = null;
      }
    });
    // 索引变化后（下架/删除/上传/恢复）已下架列表也会变化，顺手刷新。
    if (_login != null && _manageToken.isNotEmpty) {
      unawaited(_loadRemoved());
    }
  }

  /// 管理操作统一使用的 Token（三个输入框在登录/恢复后都已回填）。
  String get _manageToken => _removeToken.text.trim().isNotEmpty
      ? _removeToken.text.trim()
      : _uploadToken.text.trim();

  /// 读取已下架模块：仓库 modules/ 里有文件、但当前索引里没有的模块。
  Future<void> _loadRemoved([String? tokenOverride]) async {
    if (!mounted) return;
    final token = (tokenOverride ?? _manageToken).trim();
    if (token.isEmpty) return;
    final request = ++_removedRequest;
    setState(() {
      _loadingRemoved = true;
      _removedError = null;
    });
    try {
      final result = await widget.repository.manageListRemovedModules(token);
      if (!mounted || request != _removedRequest) return;
      final rows = result['items'];
      setState(() {
        _removed = [
          for (final row in rows is List ? rows : const [])
            if (row is Map) Map<String, dynamic>.from(row),
        ];
        _loadingRemoved = false;
      });
    } catch (failure) {
      if (!mounted || request != _removedRequest) return;
      setState(() {
        _removedError = '$failure';
        _loadingRemoved = false;
      });
    }
  }

  @override
  void initState() {
    super.initState();
    _restoreSavedToken();
  }

  /// 启动时回填已保存的 Token，若有效则自动完成验证，无需用户再次输入。
  Future<void> _restoreSavedToken() async {
    try {
      final saved = await loadBaibaoToken();
      if (saved.isEmpty) return;
      _token.text = saved;
      _uploadToken.text = saved;
      _removeToken.text = saved;
      await _verify(silent: true, tokenOverride: saved);
    } catch (_) {
      // 读取失败不影响手动输入。
    } finally {
      // 恢复流程结束：有有效 Token 则 _login 已就位，否则回落到登录界面。
      if (mounted) setState(() => _restoring = false);
    }
  }

  Future<void> _saveToken(String token) async => saveBaibaoToken(token);

  Future<void> _clearSavedToken() async {
    await clearBaibaoToken();
    _token.clear();
    _uploadToken.clear();
    _removeToken.clear();
  }

  @override
  void dispose() {
    // Token 已持久化，关闭窗口不再清空；仅释放控制器。
    _token.dispose();
    _uploadToken.dispose();
    _removeToken.dispose();
    super.dispose();
  }

  void _notify(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(message)));
  }

  /// 生成并复制当日动态密码到剪贴板。
  Future<void> _copyPassword(String password, String label) async {
    await Clipboard.setData(ClipboardData(text: password));
    _notify('${tr('已复制')} $label：$password');
  }

  Future<void> _verify({bool silent = false, String? tokenOverride}) async {
    final token = (tokenOverride ?? _token.text).trim();
    if (token.isEmpty) {
      if (!silent && mounted) setState(() => _error = tr('请先填写 GitHub Token'));
      return;
    }
    if (!silent) {
      setState(() {
        _busy = true;
        _error = null;
        _login = null;
      });
    }
    try {
      final result = await widget.repository.manageVerifyToken(token);
      // 验证通过：回填三个控制器并持久化，下次打开自动完成验证。
      _token.text = token;
      _uploadToken.text = token;
      _removeToken.text = token;
      await _saveToken(token);
      if (mounted) {
        setState(() => _login = result['login'] as String?);
      }
      // 登录成功后加载已下架模块列表。
      unawaited(_loadRemoved(token));
    } catch (failure) {
      final message = '$failure';
      // 明确失效（401/403）才清除保存的 Token，网络波动则保留。
      if (message.contains('401') ||
          message.contains('403') ||
          message.contains('无效') ||
          message.contains('权限不足')) {
        await _clearSavedToken();
        if (mounted) setState(() => _login = null);
      }
      if (!silent && mounted) setState(() => _error = message);
    } finally {
      if (!silent && mounted) setState(() => _busy = false);
    }
  }

  /// 退出登录：清掉本地保存的 Token 与登录态，回到登录界面。
  Future<void> _signOut() async {
    await _clearSavedToken();
    if (!mounted) return;
    _removedRequest++;
    setState(() {
      _login = null;
      _error = null;
      _removeId = null;
      _removed = const [];
      _removedError = null;
      _loadingRemoved = false;
    });
    _notify(tr('已退出登录'));
  }

  /// 切换某个分类的可见性。至少保留一类可见，否则提示并拒绝。
  Future<void> _toggleVisibility(bool normal) async {
    final token = _removeToken.text.trim();
    if (_login == null || token.isEmpty) {
      _notify(tr('请先验证 Token'));
      return;
    }
    var nextNormal = normal ? !_visibility.normal : _visibility.normal;
    var nextAdult = normal ? _visibility.adult : !_visibility.adult;
    if (!nextNormal && !nextAdult) {
      _notify(normal ? tr('普通是最后一类可见，不能关闭') : tr('限制是最后一类可见，不能关闭'));
      return;
    }
    setState(() => _busy = true);
    try {
      final result = await widget.repository.manageSetVisibility(token, nextNormal, nextAdult);
      _applyIndexSnapshot(result);
      _notify(tr('可见性已更新'));
    } catch (failure) {
      _notify('${tr('设置失败')}：$failure');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _upload() async {
    final token = _uploadToken.text.trim();
    if (_login == null || token.isEmpty) {
      _notify(tr('请先验证 Token'));
      return;
    }
    final file = await FilePicker.pickFile(
      type: FileType.custom,
      allowedExtensions: ['zip'],
    );
    if (file == null) return;
    var location = file.path;
    if (location == null) {
      final size = await file.length();
      if (size == null || size > 8 * 1024 * 1024) {
        _notify(tr('安装包过大或无法读取'));
        return;
      }
      final temp = path.join(
        (await getApplicationCacheDirectory()).path,
        'baibao-upload.zip',
      );
      await File(temp).writeAsBytes(await file.readAsBytes());
      location = temp;
    }
    setState(() => _busy = true);
    try {
      final result = await widget.repository.manageUploadModule(token, location);
      if (result['duplicate'] == true) {
        _notify('${tr('该版本已存在，未重复上传')}：${result['name'] ?? result['id']} v${result['version'] ?? ''}');
      } else {
        _notify('${tr('已上传')} ${result['name'] ?? result['id']} ${result['version'] ?? ''} → ${result['path'] ?? result['repo'] ?? ''}');
      }
      _applyIndexSnapshot(result);
    } catch (failure) {
      _notify('${tr('上传失败')}：$failure');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 从本机已安装的模块里选一个，直接上传到百宝袋仓库（无需选 zip）。
  Future<void> _uploadInstalled() async {
    final token = _uploadToken.text.trim();
    if (_login == null || token.isEmpty) {
      _notify(tr('请先验证 Token'));
      return;
    }
    if (widget.installedModules.isEmpty) {
      _notify(tr('没有已安装的模块可上传'));
      return;
    }
    final onlineVersions = <String, String>{
      for (final entry in _modules) entry.id: entry.version,
    };
    final module = await showDialog<SourceModule>(
      context: context,
      builder: (_) => _InstalledModulePicker(
        modules: widget.installedModules,
        onlineVersions: onlineVersions,
      ),
    );
    if (module == null || !mounted) return;
    setState(() => _busy = true);
    try {
      final result = await widget.repository.manageUploadInstalledModule(
        token,
        module.id,
      );
      if (result['duplicate'] == true) {
        _notify('${tr('该版本已存在，未重复上传')}：${result['name'] ?? result['id']} v${result['version'] ?? ''}');
      } else {
        _notify('${tr('已上传')} ${result['name'] ?? result['id']} ${result['version'] ?? ''} → ${result['path'] ?? result['repo'] ?? ''}');
      }
      _applyIndexSnapshot(result);
    } catch (failure) {
      _notify('${tr('上传失败')}：$failure');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _remove() async {
    final token = _removeToken.text.trim();
    final id = _removeId;
    if (_login == null || token.isEmpty) {
      _notify(tr('请先验证 Token'));
      return;
    }
    if (id == null || id.isEmpty) {
      _notify(tr('请选择要下架的模块'));
      return;
    }
    final ok = await showDialog<bool>(
      context: context,
      builder: (_) => AlertDialog(
        title: Text(tr('确认下架')),
        content: Text('${tr('从百宝袋索引移除模块')} "$id"？\n${tr('仓库不会被删除，仍可重新上架。')}'),
        actions: [
          FocusRing(
            radius: 20,
            child: TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: Text(tr('取消')),
            ),
          ),
          FocusRing(
            radius: 20,
            child: FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: Text(tr('下架')),
            ),
          ),
        ],
      ),
    );
    if (ok != true) return;
    setState(() => _busy = true);
    try {
      final result = await widget.repository.manageRemoveModule(token, id);
      _notify('${tr('已下架')} $id');
      _applyIndexSnapshot(result);
    } catch (failure) {
      _notify('${tr('下架失败')}：$failure');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _deleteRepo() async {
    final token = _removeToken.text.trim();
    final id = _removeId;
    if (_login == null || token.isEmpty) {
      _notify(tr('请先验证 Token'));
      return;
    }
    if (id == null || id.isEmpty) {
      _notify(tr('请选择要下架的模块'));
      return;
    }
    final ok = await showDialog<bool>(
      context: context,
      builder: (_) => AlertDialog(
        title: Row(
          children: [
            const Icon(Icons.warning_amber_rounded, color: Colors.red),
            const SizedBox(width: 10),
            Text(tr('确认彻底删除')),
          ],
        ),
        content: Text(
          '${tr('将永久删除模块')} "$id" ${tr('在百宝袋仓库中的模块文件与所有索引记录，无法恢复。')}\n\n${tr('此操作不可撤销，仓库本身与其它模块不受影响。')}',
        ),
        actions: [
          FocusRing(
            radius: 20,
            child: TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: Text(tr('取消')),
            ),
          ),
          FocusRing(
            radius: 20,
            child: FilledButton(
              style: FilledButton.styleFrom(backgroundColor: Colors.red),
              onPressed: () => Navigator.pop(context, true),
              child: Text(tr('彻底删除')),
            ),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    setState(() => _busy = true);
    try {
      final result = await widget.repository.manageDeleteModuleRepo(token, id);
      final files = (result['deletedFiles'] as List?)?.length ?? 0;
      _notify('${tr('已彻底删除')} $id${tr('，删除文件数')}：$files');
      _applyIndexSnapshot(result);
    } catch (failure) {
      _notify('${tr('删除失败')}：$failure');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 恢复上架：把已下架模块重新写回索引。下架只改索引不删文件，
  /// 这里让 JSON 后端从仓库读回 manifest.json 与 main.js 并重算校验值。
  Future<void> _restore(String id) async {
    final token = _manageToken;
    if (_login == null || token.isEmpty) {
      _notify(tr('请先验证 Token'));
      return;
    }
    final row = _removed.firstWhere(
      (item) => '${item['id']}' == id,
      orElse: () => const <String, dynamic>{},
    );
    final label = '${row['name'] ?? id} ${row['version'] ?? ''}'.trim();
    final ok = await showDialog<bool>(
      context: context,
      builder: (_) => AlertDialog(
        title: Text(tr('确认恢复上架')),
        content: Text('${tr('将模块重新加入百宝袋索引')} "$id"？\n${tr('仓库文件仍在，无需重新上传。')}'),
        actions: [
          FocusRing(
            radius: 20,
            child: TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: Text(tr('取消')),
            ),
          ),
          FocusRing(
            radius: 20,
            child: FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: Text(tr('恢复上架')),
            ),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    setState(() => _busy = true);
    try {
      final result = await widget.repository.manageRestoreModule(token, id);
      _notify('${tr('已恢复上架')} ${result['name'] ?? label} ${result['version'] ?? ''}'.trim());
      _applyIndexSnapshot(result);
    } catch (failure) {
      _notify('${tr('恢复上架失败')}：$failure');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 模块选择独立窗口：列出全部已上架模块，显示名称 / id / 版本 / 安装状态，
  /// 选中后返回该模块 id。右上角带关闭按钮。
  Future<String?> _pickModule(String title) => showDialog<String>(
        context: context,
        builder: (_) => _ModulePicker(
          title: title,
          modules: _modules,
          installedIds: widget.installedIds,
        ),
      );

  Future<void> _chooseRemove() async {
    final id = await _pickModule(tr('选择要下架的模块'));
    if (id != null) setState(() => _removeId = id);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Dialog.fullscreen(
      child: Scaffold(
        appBar: AppBar(
          leading: const Icon(Icons.admin_panel_settings_rounded),
          title: Text(tr('管理百宝袋')),
          centerTitle: false,
          actions: [
            if (_login != null)
              IconButton(
                tooltip: tr('退出登录'),
                icon: const Icon(Icons.logout_rounded),
                onPressed: _busy ? null : _signOut,
              ),
            IconButton(
              tooltip: tr('关闭'),
              icon: const Icon(Icons.close_rounded),
              onPressed: _busy ? null : () => Navigator.pop(context, _dirty),
            ),
          ],
        ),
        body: SafeArea(
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 720),
              // 恢复中只显示进度，不闪现登录界面；已登录直达管理功能。
              child: _restoring
                  ? const Center(child: CircularProgressIndicator())
                  : (_login == null ? _buildLogin(theme) : _buildManager(theme)),
            ),
          ),
        ),
      ),
    );
  }

  /// 未登录界面：输入并验证 GitHub Token。
  Widget _buildLogin(ThemeData theme) => ListView(
        padding: const EdgeInsets.fromLTRB(20, 20, 20, 40),
        children: [
          Icon(Icons.key_rounded, size: 48, color: theme.colorScheme.primary),
          const SizedBox(height: 16),
          Text(
            tr('填入你自己的 GitHub Token（需勾选 repo 权限）。Token 会保存在本机，仅在失效或退出后需重新输入。'),
            style: TextStyle(
              fontSize: 13,
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 12),
          FormTextField(
            controller: _token,
            obscure: true,
            enabled: !_busy,
            decoration: InputDecoration(
              labelText: 'GitHub Token',
              errorText: _error,
            ),
          ),
          const SizedBox(height: 12),
          Align(
            alignment: Alignment.centerLeft,
            child: FilledButton.icon(
              onPressed: _busy ? null : _verify,
              icon: const Icon(Icons.verified_user_rounded),
              label: Text(_busy ? tr('验证中…') : tr('验证 Token')),
            ),
          ),
        ],
      );

  /// 已登录界面：直接进入管理功能，不再显示 Token 输入框。
  Widget _buildManager(ThemeData theme) => ListView(
        padding: const EdgeInsets.fromLTRB(20, 20, 20, 40),
        children: [
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: CircleAvatar(
              child: Text((_login ?? '?').substring(0, 1).toUpperCase()),
            ),
            title: Text('${tr('已登录')}: $_login', style: const TextStyle(fontWeight: FontWeight.w700)),
            subtitle: Text(tr('Token 已保存')),
            trailing: Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              decoration: BoxDecoration(
                color: theme.colorScheme.primaryContainer,
                borderRadius: BorderRadius.circular(20),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    '$_visibleModuleCount',
                    style: TextStyle(
                      fontWeight: FontWeight.w700,
                      fontSize: 18,
                      color: theme.colorScheme.onPrimaryContainer,
                    ),
                  ),
                  Text(
                    tr('显示中'),
                    style: TextStyle(
                      fontSize: 11,
                      color: theme.colorScheme.onPrimaryContainer,
                    ),
                  ),
                ],
              ),
            ),
          ),
          const Divider(),
          const SizedBox(height: 12),
          GroupCard(children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 6),
              child: Text(
                tr('内容可见性'),
                style: const TextStyle(fontWeight: FontWeight.w700),
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Wrap(
                spacing: 12,
                children: [
                  FilterChip(
                    avatar: Icon(
                      Icons.public_rounded,
                      size: 18,
                      color: _visibility.normal ? theme.colorScheme.primary : null,
                    ),
                    label: Text(tr('普通')),
                    selected: _visibility.normal,
                    onSelected: _busy ? null : (_) => _toggleVisibility(true),
                  ),
                  FilterChip(
                    avatar: Icon(
                      Icons.no_adult_content_rounded,
                      size: 18,
                      color: _visibility.adult ? theme.colorScheme.primary : null,
                    ),
                    label: Text(tr('限制')),
                    selected: _visibility.adult,
                    onSelected: _busy ? null : (_) => _toggleVisibility(false),
                  ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
              child: Text(
                tr('开关控制所有用户在百宝袋能看到的分类；两类都关会让百宝袋空掉，所以至少要保留一类可见。'),
                style: TextStyle(
                  fontSize: 12,
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ),
          ]),
          const SizedBox(height: 16),
          GroupCard(children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 14, 16, 4),
              child: Text(
                tr('上传模块'),
                style: const TextStyle(fontWeight: FontWeight.w700),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 14),
              child: Wrap(
                spacing: 12,
                runSpacing: 8,
                children: [
                  FilledButton.icon(
                    onPressed: _busy ? null : _upload,
                    icon: const Icon(Icons.upload_file_rounded),
                    label: Text(tr('选择文件')),
                  ),
                  OutlinedButton.icon(
                    onPressed: _busy ? null : _uploadInstalled,
                    icon: const Icon(Icons.extension_rounded),
                    label: Text(tr('上传已安装模块')),
                  ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 14),
              child: Text(
                tr('选择 zip（需含 manifest.json 与 main.js），或上传本机已安装的模块，推送到索引仓库并加入百宝袋。'),
                style: TextStyle(
                  fontSize: 12,
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ),
          ]),
          const SizedBox(height: 16),
          GroupCard(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 14, 16, 6),
                child: Text(
                  tr('下架模块'),
                  style: const TextStyle(fontWeight: FontWeight.w700),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 6, 16, 6),
                child: OutlinedButton.icon(
                  onPressed: _busy ? null : _chooseRemove,
                  icon: const Icon(Icons.list_alt_rounded),
                  label: Text(tr('选择要下架的模块')),
                ),
              ),
              if (_removeId != null)
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  child: Text(
                    '${tr('已选择')}：$_removeId',
                    style: TextStyle(
                      color: theme.colorScheme.primary,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 14),
                child: Wrap(
                  spacing: 12,
                  runSpacing: 8,
                  children: [
                    OutlinedButton.icon(
                      onPressed: _busy || _removeId == null ? null : _remove,
                      icon: const Icon(Icons.delete_outline_rounded),
                      label: Text(tr('从百宝袋下架')),
                    ),
                    OutlinedButton.icon(
                      onPressed: _busy || _removeId == null ? null : _deleteRepo,
                      style: OutlinedButton.styleFrom(
                        foregroundColor: Colors.red,
                        side: BorderSide(color: Colors.red.withValues(alpha: 0.6)),
                      ),
                      icon: const Icon(Icons.delete_forever_rounded),
                      label: Text(tr('彻底删除模块文件')),
                    ),
                  ],
                ),
              ),
              const Divider(height: 24),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 8, 4),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        '${tr('已下架模块')}（${_removed.length}）',
                        style: const TextStyle(fontWeight: FontWeight.w600),
                      ),
                    ),
                    if (_loadingRemoved)
                      const Padding(
                        padding: EdgeInsets.all(12),
                        child: SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        ),
                      )
                    else
                      IconButton(
                        tooltip: tr('刷新已下架模块'),
                        visualDensity: VisualDensity.compact,
                        icon: const Icon(Icons.refresh_rounded, size: 20),
                        onPressed: _busy ? null : () => _loadRemoved(),
                      ),
                  ],
                ),
              ),
              if (_removedError != null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 14),
                  child: Text(
                    '${tr('读取已下架模块失败')}：$_removedError',
                    style: TextStyle(fontSize: 12, color: theme.colorScheme.error),
                  ),
                )
              else if (!_loadingRemoved && _removed.isEmpty)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 14),
                  child: Text(
                    tr('暂无已下架模块（彻底删除的模块不在此列）'),
                    style: TextStyle(
                      fontSize: 12,
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                )
              else
                for (final row in _removed)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 2, 16, 4),
                    child: Row(
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                '${row['name'] ?? row['id']} ${row['version'] ?? ''}'.trim(),
                                style: const TextStyle(fontWeight: FontWeight.w600),
                              ),
                              Text(
                                '${row['id']}${row['adult'] == true ? ' · ${tr('限制')}' : ''}',
                                style: TextStyle(
                                  fontSize: 12,
                                  color: theme.colorScheme.onSurfaceVariant,
                                ),
                              ),
                            ],
                          ),
                        ),
                        OutlinedButton.icon(
                          onPressed: _busy ? null : () => _restore('${row['id']}'),
                          icon: const Icon(Icons.restore_rounded, size: 18),
                          label: Text(tr('恢复上架')),
                        ),
                      ],
                    ),
                  ),
              const SizedBox(height: 10),
            ],
          ),
          const SizedBox(height: 16),
          GroupCard(children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 14, 16, 6),
              child: Text(
                tr('动态密码'),
                style: const TextStyle(fontWeight: FontWeight.w700),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
              child: Text(
                tr('安装密码 3 小时内有效；百宝袋密码 30 天有效，分普通/含限制两种权限'),
                style: TextStyle(
                  fontSize: 12,
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 14),
              child: Wrap(
                spacing: 12,
                runSpacing: 8,
                children: [
                  OutlinedButton.icon(
                    onPressed: () => unawaited(_copyPassword(
                      appInstallPassword(),
                      tr('App 安装密码'),
                    )),
                    icon: const Icon(Icons.copy_rounded),
                    label: Text(tr('生成 App 安装密码')),
                  ),
                  OutlinedButton.icon(
                    onPressed: () => unawaited(_copyPassword(
                      baibaoPassword(),
                      tr('百宝袋密码（普通）'),
                    )),
                    icon: const Icon(Icons.copy_rounded),
                    label: Text(tr('生成百宝袋密码（普通）')),
                  ),
                  OutlinedButton.icon(
                    onPressed: () => unawaited(_copyPassword(
                      baibaoFullPassword(),
                      tr('百宝袋密码（含限制）'),
                    )),
                    icon: const Icon(Icons.copy_rounded),
                    label: Text(tr('生成百宝袋密码（含限制）')),
                  ),
                ],
              ),
            ),
          ]),
        ],
      );
}

/// 已安装模块相对百宝袋线上索引的上架状态。
enum _UploadState { none, outdated, uploaded }

class _InstalledRow {
  const _InstalledRow(this.module, this.state, this.onlineVersion);
  final SourceModule module;
  final _UploadState state;
  final String? onlineVersion;
}

/// 已安装模块选择窗口：列出本机已安装的模块，标注上架状态，点选一个直接上传。
/// 未上传的排最前，可更新次之，已上传最后；支持只看未上传与重复上传二次确认。
class _InstalledModulePicker extends StatefulWidget {
  const _InstalledModulePicker({
    required this.modules,
    required this.onlineVersions,
  });

  final List<SourceModule> modules;
  // 线上百宝袋索引里每个 id 的最高版本，用于判断未上传/可更新/已上传。
  final Map<String, String> onlineVersions;

  @override
  State<_InstalledModulePicker> createState() => _InstalledModulePickerState();
}

class _InstalledModulePickerState extends State<_InstalledModulePicker> {
  bool _onlyMissing = false;

  _UploadState _stateOf(SourceModule module) {
    final online = widget.onlineVersions[module.id];
    if (online == null) return _UploadState.none;
    if (isNewerModuleVersion(module.version, online)) return _UploadState.outdated;
    return _UploadState.uploaded;
  }

  Future<void> _pick(SourceModule module, _UploadState state) async {
    if (state == _UploadState.uploaded) {
      // 已上架的模块再点一次先确认，避免手滑重复上传。
      final navigator = Navigator.of(context);
      final ok = await showDialog<bool>(
        context: context,
        builder: (_) => AlertDialog(
          title: Text(tr('确认重新上传')),
          content: Text(
            tr('{0} 已上架，是否用本机版本重新上传？', [
              module.name.isEmpty ? module.id : module.name,
            ]),
          ),
          actions: [
            FocusRing(
              radius: 20,
              child: TextButton(
                onPressed: () => Navigator.pop(context, false),
                child: Text(tr('取消')),
              ),
            ),
            FocusRing(
              radius: 20,
              child: FilledButton(
                onPressed: () => Navigator.pop(context, true),
                child: Text(tr('重新上传')),
              ),
            ),
          ],
        ),
      );
      if (!mounted || ok != true) return;
      navigator.pop(module);
      return;
    }
    Navigator.pop(context, module);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final rows = [
      for (final module in widget.modules)
        _InstalledRow(module, _stateOf(module), widget.onlineVersions[module.id]),
    ];
    // 统计：线上有记录（含可更新）算已上传，线上没有算未上传。
    final uploadedCount = rows.where((r) => r.state != _UploadState.none).length;
    final missingCount = rows.length - uploadedCount;
    final visible = [
      ...rows.where((r) => !_onlyMissing || r.state == _UploadState.none),
    ];
    const rank = {
      _UploadState.none: 0,
      _UploadState.outdated: 1,
      _UploadState.uploaded: 2,
    };
    visible.sort((a, b) {
      final byState = rank[a.state]!.compareTo(rank[b.state]!);
      if (byState != 0) return byState;
      final byName = a.module.name.compareTo(b.module.name);
      return byName != 0 ? byName : a.module.id.compareTo(b.module.id);
    });

    return Dialog.fullscreen(
      child: Scaffold(
        appBar: AppBar(
          title: Text(tr('选择已安装的模块上传')),
          centerTitle: false,
          actions: [
            IconButton(
              tooltip: tr('关闭'),
              icon: const Icon(Icons.close_rounded),
              onPressed: () => Navigator.pop(context),
            ),
          ],
        ),
        body: SafeArea(
          child: Column(
            children: [
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        tr('本机 {0} · 已上传 {1} · 未上传 {2}', [
                          rows.length,
                          uploadedCount,
                          missingCount,
                        ]),
                        style: theme.textTheme.bodyMedium,
                      ),
                    ),
                    FilterChip(
                      label: Text(tr('只看未上传')),
                      selected: _onlyMissing,
                      onSelected: (value) =>
                          setState(() => _onlyMissing = value),
                    ),
                  ],
                ),
              ),
              Expanded(
                child: ListView.separated(
                  padding: const EdgeInsets.symmetric(vertical: 8),
                  itemCount: visible.length,
                  separatorBuilder: (_, _) => const Divider(height: 1),
                  itemBuilder: (context, index) {
                    final row = visible[index];
                    final module = row.module;
                    late final String status;
                    late final IconData icon;
                    late final Color? color;
                    switch (row.state) {
                      case _UploadState.none:
                        status = tr('未上传');
                        icon = Icons.cloud_upload_outlined;
                        color = theme.colorScheme.primary;
                      case _UploadState.outdated:
                        status = '${tr('可更新')} v${row.onlineVersion}→v${module.version}';
                        icon = Icons.system_update_alt_rounded;
                        color = Colors.orange;
                      case _UploadState.uploaded:
                        status = tr('已上传');
                        icon = Icons.check_circle_outline;
                        color = theme.disabledColor;
                    }
                    return ListTile(
                      leading: const Icon(Icons.extension_rounded),
                      title: Text(
                        module.name.isEmpty ? module.id : module.name,
                        style: const TextStyle(fontWeight: FontWeight.w600),
                      ),
                      subtitle: Text(
                        '${module.adult ? tr('限制') : tr('普通')}  ·  ${module.id}'
                        '${module.version.isEmpty ? '' : '  ·  v${module.version}'}'
                        '  ·  $status',
                      ),
                      trailing: Icon(icon, size: 20, color: color),
                      onTap: () => _pick(module, row.state),
                    );
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 模块选择窗口：全屏、右上角关闭，按名称排序，逐条显示名称 / id / 版本 / 已安装。
class _ModulePicker extends StatelessWidget {
  const _ModulePicker({
    required this.title,
    required this.modules,
    required this.installedIds,
  });

  final String title;
  final List<ModuleIndexEntry> modules;
  final Set<String> installedIds;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final sorted = [...modules]..sort((a, b) {
      final byName = a.name.compareTo(b.name);
      return byName != 0 ? byName : a.id.compareTo(b.id);
    });
    return Dialog.fullscreen(
      child: Scaffold(
        appBar: AppBar(
          title: Text(title),
          centerTitle: false,
          actions: [
            IconButton(
              tooltip: tr('关闭'),
              icon: const Icon(Icons.close_rounded),
              onPressed: () => Navigator.pop(context),
            ),
          ],
        ),
        body: SafeArea(
          child: ListView.separated(
            padding: const EdgeInsets.symmetric(vertical: 8),
            itemCount: sorted.length,
            separatorBuilder: (_, _) => const Divider(height: 1),
            itemBuilder: (context, index) {
              final module = sorted[index];
              final installed = installedIds.contains(module.id);
              return ListTile(
                leading: const Icon(Icons.extension_rounded),
                title: Text(
                  module.name.isEmpty ? module.id : module.name,
                  style: const TextStyle(fontWeight: FontWeight.w600),
                ),
                subtitle: Text(
                  '${module.adult ? tr('限制') : tr('普通')}  ·  ${module.id}  ·  v${module.version}${installed ? '  ·  ${tr('已安装')}' : ''}',
                ),
                trailing: installed
                    ? Icon(Icons.check_circle_rounded, color: theme.colorScheme.primary, size: 20)
                    : const Icon(Icons.download_outlined, size: 20),
                onTap: () => Navigator.pop(context, module.id),
              );
            },
          ),
        ),
      ),
    );
  }
}
