import 'app_language.dart';

class SourceModule {
  const SourceModule({
    required this.id,
    required this.name,
    this.version = '',
    this.description = '',
    this.hosts = const [],
    this.capabilities = const [],
    this.adult = false,
    this.installed = false,
    this.previous = '',
    this.token = '',
    this.error = '',
  });
  factory SourceModule.fromJson(Map<String, dynamic> json) => SourceModule(
    id: json['id'] as String? ?? '',
    name: json['name'] as String? ?? '',
    version: json['version'] as String? ?? '',
    description: json['description'] as String? ?? '',
    hosts: (json['hosts'] as List? ?? const []).whereType<String>().toList(),
    capabilities: (json['capabilities'] as List? ?? const [])
        .whereType<String>()
        .toList(),
    adult: json['adult'] == true,
    installed: json['installed'] == true,
    previous: json['previous'] as String? ?? '',
    token: json['token'] as String? ?? '',
    error: json['error'] as String? ?? '',
  );
  final String id;
  final String name;
  final String version;
  final String description;
  final List<String> hosts;
  final List<String> capabilities;
  final bool adult;
  final bool installed;
  final String previous;
  final String token;
  final String error;
}

class ModuleIndexEntry {
  const ModuleIndexEntry({
    required this.id,
    required this.name,
    required this.version,
    this.description = '',
    this.repo = '',
    this.adult = false,
    this.bundled = false,
  });
  factory ModuleIndexEntry.fromJson(Map<String, dynamic> json) =>
      ModuleIndexEntry(
        id: json['id'] as String? ?? '',
        name: json['name'] as String? ?? '',
        version: json['version'] as String? ?? '',
        description: json['description'] as String? ?? '',
        repo: json['repo'] as String? ?? '',
        adult: json['adult'] == true,
        bundled: json['bundled'] == true,
      );
  final String id;
  final String name;
  final String version;
  final String description;
  final String repo;
  final bool adult;
  final bool bundled;
}

/// 百宝袋全部分类可见性配置。normal/adult 分别控制普通/限制级模块是否展示。
/// 缺省时两类都为 true，兼容旧索引（没有 visibility 字段）。
class ModuleVisibility {
  const ModuleVisibility({this.normal = true, this.adult = true});
  factory ModuleVisibility.fromJson(Map<String, dynamic>? json) {
    if (json == null) return const ModuleVisibility();
    final normal = json['normal'] == true;
    final adult = json['adult'] == true;
    // 两个都 false 视为未配置，回落为都显示。
    if (!normal && !adult) return const ModuleVisibility();
    return ModuleVisibility(normal: normal, adult: adult);
  }
  final bool normal;
  final bool adult;
}

class ModuleStore {
  const ModuleStore(
    this.entries, {
    this.warning = '',
    this.visibility = const ModuleVisibility(),
  });
  final List<ModuleIndexEntry> entries;
  final String warning;
  final ModuleVisibility visibility;
}

bool isNewerModuleVersion(String latest, String installed) {
  // 版本号允许 1~4 段数字（如 1.11 与 1.11.0 视为相同），缺失段按 0 对齐。
  // 任何一段无法解析为非负整数即视为非法版本：非法版本一律不提示更新，
  // 避免把「1.0.9」错判成比「1.11」更新。
  List<int>? parse(String version) {
    final parts = version.trim().split('.');
    if (parts.isEmpty || parts.length > 4) return null;
    final result = <int>[];
    for (final part in parts) {
      final number = int.tryParse(part.trim());
      if (number == null || number < 0) return null;
      result.add(number);
    }
    return result;
  }

  final next = parse(latest);
  final current = parse(installed);
  if (next == null || current == null) return false;
  final width = next.length > current.length ? next.length : current.length;
  for (var index = 0; index < width; index++) {
    final a = index < next.length ? next[index] : 0;
    final b = index < current.length ? current[index] : 0;
    if (a != b) return a > b;
  }
  return false;
}

Map<String, String> get moduleCapabilityNames => {
  'search': tr('搜索'),
  'account': tr('账号登录'),
  'suggestions': tr('搜索联想'),
  'recommendations': tr('推荐'),
  'danmaku': tr('弹幕'),
  'devices': tr('设备注册'),
  'rankings': tr('榜单'),
  'seasons': tr('分季'),
  'cover': tr('封面'),
  'metadata': tr('补充信息'),
  'catalogState': tr('目录状态'),
};

String? missingSourceHint(Map<String, int> counts, String unit) {
  final total = counts.values.fold(0, (sum, count) => sum + count);
  return total == 0
      ? null
      : tr('有 {0} {1}来自未安装的站源，在 我的 › 模块 安装后恢复显示', [total, unit]);
}
