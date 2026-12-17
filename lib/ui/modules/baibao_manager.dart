import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';

import '../../app_language.dart';
import '../../core_bridge.dart';
import '../../source_modules.dart';
import '../widgets/focus_ring.dart';
import '../widgets/form_text_field.dart';
import '../widgets/group_card.dart';

/// 百宝袋自助管理面板：用用户自己的 GitHub Token 上传/下架模块。
/// Token 只保存在本对话框的内存里，关闭即丢弃，不写入任何持久化存储。
Future<bool?> showBaibaoManager(
  BuildContext context, {
  required AppRepository repository,
  required ModuleStore index,
}) =>
    showDialog<bool>(
      context: context,
      builder: (_) => _BaibaoManager(repository: repository, index: index),
    );

class _BaibaoManager extends StatefulWidget {
  const _BaibaoManager({required this.repository, required this.index});
  final AppRepository repository;
  final ModuleStore index;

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
  String? _removeId;

  // 每个 id 只保留最高版本，供下架下拉选择。
  late final List<ModuleIndexEntry> _modules = () {
    final latest = <String, ModuleIndexEntry>{};
    for (final entry in widget.index.entries) {
      final current = latest[entry.id];
      if (current == null || isNewerModuleVersion(entry.version, current.version)) {
        latest[entry.id] = entry;
      }
    }
    final list = latest.values.toList()..sort((a, b) => a.id.compareTo(b.id));
    return list;
  }();

  @override
  void dispose() {
    // Token 用完即弃：清空内存中的控制器文本。
    _token.clear();
    _uploadToken.clear();
    _removeToken.clear();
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

  Future<void> _verify() async {
    final token = _token.text.trim();
    if (token.isEmpty) {
      setState(() => _error = tr('请先填写 GitHub Token'));
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
      _login = null;
    });
    try {
      final result = await widget.repository.manageVerifyToken(token);
      // 验证通过：把 token 复制到另两个控制器，避免用户重复粘贴。
      _uploadToken.text = token;
      _removeToken.text = token;
      if (mounted) {
        setState(() => _login = result['login'] as String?);
      }
    } catch (failure) {
      if (mounted) setState(() => _error = '$failure');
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
      _notify('${tr('已上传')} ${result['name'] ?? result['id']} ${result['version'] ?? ''} → ${result['repo']} (${result['tag']})');
      if (mounted) Navigator.pop(context, true);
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
      await widget.repository.manageRemoveModule(token, id);
      _notify('${tr('已下架')} $id');
      if (mounted) Navigator.pop(context, true);
    } catch (failure) {
      _notify('${tr('下架失败')}：$failure');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Row(
      children: [
        const Icon(Icons.admin_panel_settings_rounded),
        const SizedBox(width: 10),
        Text(tr('管理百宝袋')),
      ],
    ),
    content: SizedBox(
      width: 460,
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 14,
          children: [
            Text(
              tr('填入你自己的 GitHub Token（需勾选 repo 权限）。Token 只在本窗口内使用，关闭即丢弃。'),
              style: TextStyle(
                fontSize: 13,
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ),
            FormTextField(
              controller: _token,
              obscure: true,
              enabled: !_busy,
              decoration: InputDecoration(
                labelText: 'GitHub Token',
                errorText: _error,
                helperText: _login != null ? '${tr('已登录')}: $_login' : null,
              ),
            ),
            FocusRing(
              radius: 20,
              child: FilledButton.icon(
                onPressed: _busy ? null : _verify,
                icon: const Icon(Icons.verified_user_rounded),
                label: Text(_busy && _login == null ? tr('验证中…') : tr('验证 Token')),
              ),
            ),
            if (_login != null) ...[
              const Divider(),
              GroupCard(children: [
                ListTile(
                  leading: const Icon(Icons.upload_rounded),
                  title: Text(tr('上传模块')),
                  subtitle: Text(tr('选择模块 zip（含 manifest.json 与 main.js），推送到你的仓库并加入百宝袋')),
                  trailing: FilledButton(
                    onPressed: _busy ? null : _upload,
                    child: Text(tr('选择文件')),
                  ),
                ),
              ]),
              GroupCard(
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
                    child: Text(tr('下架模块'), style: const TextStyle(fontWeight: FontWeight.w700)),
                  ),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    child: DropdownButtonFormField<String>(
                      initialValue: _removeId,
                      decoration: InputDecoration(
                        labelText: tr('选择要下架的模块'),
                        isDense: true,
                      ),
                      items: [
                        for (final module in _modules)
                          DropdownMenuItem<String>(
                            value: module.id,
                            child: Text('${module.id} · ${module.version}'),
                          ),
                      ],
                      onChanged: _busy ? null : (value) => setState(() => _removeId = value),
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
                    child: Align(
                      alignment: Alignment.centerLeft,
                      child: OutlinedButton.icon(
                        onPressed: _busy ? null : _remove,
                        icon: const Icon(Icons.delete_outline_rounded),
                        label: Text(tr('从百宝袋下架')),
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ],
        ),
      ),
    ),
    actions: [
      FocusRing(
        radius: 20,
        child: TextButton(
          onPressed: _busy ? null : () => Navigator.pop(context),
          child: Text(tr('关闭')),
        ),
      ),
    ],
  );
}
