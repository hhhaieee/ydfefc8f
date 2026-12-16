import 'dart:async';
import 'dart:io';

import '../core_bridge.dart';
import '../models.dart';
import '../ranking_models.dart';

/// 「数据源诊断」数据层：只调用 App 已有的片源能力并计时，不实现取流逻辑。
/// 设计对齐黑果夜剧的同名功能，但适配本项目的数据驱动片源模型。

/// 错误分类：区分上游错误 / 参数错误 / 暂不支持，供 UI 展示与报告使用。
enum DiagnosisErrorKind { upstream, parameter, unsupported }

extension DiagnosisErrorKindLabel on DiagnosisErrorKind {
  String get label => switch (this) {
    DiagnosisErrorKind.upstream => '上游错误',
    DiagnosisErrorKind.parameter => '参数错误',
    DiagnosisErrorKind.unsupported => '暂不支持',
  };

  /// 给用户的下一步操作建议，让「详细检测」不止于打勾，而是能指导修复。
  String get advice => switch (this) {
    DiagnosisErrorKind.upstream => '稍后重试，或在该源卡片切换代理方式',
    DiagnosisErrorKind.parameter => '模块参数可能已失效，尝试更新该站源模块',
    DiagnosisErrorKind.unsupported => '该源暂未适配此能力，可忽略此项',
  };
}

/// 检测结论三态：全部通过 / 部分可用 / 不可用（另含未检测）。
enum DiagnosisHealth { healthy, partial, unavailable, unknown }

extension DiagnosisHealthLabel on DiagnosisHealth {
  String get label => switch (this) {
    DiagnosisHealth.healthy => '全部通过',
    DiagnosisHealth.partial => '部分可用',
    DiagnosisHealth.unavailable => '不可用',
    DiagnosisHealth.unknown => '未检测',
  };
}

/// 检测来源：快速检测（秒级，仅列表/搜索一步）/ 完整检测（逐项深入）。
enum DiagnosisSource { quick, full }

/// 诊断过程中抛出的、带分类与可选验证链接的错误。
class DiagnosisFailure implements Exception {
  DiagnosisFailure(
    this.message, {
    this.kind = DiagnosisErrorKind.upstream,
    this.verifyUrl,
  });
  final String message;
  final DiagnosisErrorKind kind;
  final String? verifyUrl;
  @override
  String toString() => message;
}

/// 探测模式：核心主站深度A、第二主站深度B、其余标准。
enum DiagnosisMode { deepA, deepB, standard }

extension DiagnosisModeLabel on DiagnosisMode {
  String get label => switch (this) {
    DiagnosisMode.deepA => '深度A',
    DiagnosisMode.deepB => '深度B',
    DiagnosisMode.standard => '标准',
  };
}

/// 单个探测步骤的结果。
class DiagnosisStep {
  const DiagnosisStep({
    required this.name,
    required this.ok,
    required this.ms,
    required this.info,
    this.kind,
    this.verifyUrl,
    this.essential = true,
  });
  final String name;
  final bool ok;
  final int ms;
  final String info;
  final DiagnosisErrorKind? kind;
  final String? verifyUrl;

  /// 核心步骤失败即判定该源不可用；参考步骤（如榜单、分页、流参数）失败
  /// 只降级为「部分可用」，避免把还能正常播放的源误判为坏源。
  final bool essential;

  String get glyph => ok ? '✓' : '✗';
}

/// 单个片源的诊断结果。
class DiagnosisResult {
  DiagnosisResult({
    this.steps = const [],
    this.running = false,
    this.done = false,
    this.mode = DiagnosisMode.standard,
    this.source = DiagnosisSource.full,
  });
  final List<DiagnosisStep> steps;
  final bool running;
  final bool done;
  final DiagnosisMode mode;
  final DiagnosisSource source;

  bool get allOK => done && steps.isNotEmpty && steps.every((s) => s.ok);
  int get totalMs => steps.fold(0, (sum, s) => sum + s.ms);
  int get passed => steps.where((s) => s.ok).length;

  /// 三态结论：核心步骤全过=healthy；仅参考步骤失败=partial；
  /// 任一核心步骤失败=unavailable。快速检测结果恒为单步核心，语义不变。
  DiagnosisHealth get health {
    if (running || !done || steps.isEmpty) return DiagnosisHealth.unknown;
    if (steps.any((s) => s.essential && !s.ok)) {
      return DiagnosisHealth.unavailable;
    }
    if (steps.any((s) => !s.ok)) return DiagnosisHealth.partial;
    return DiagnosisHealth.healthy;
  }

  String get summary {
    if (running) return '检测中…';
    if (!done) return '未检测';
    return switch (health) {
      DiagnosisHealth.healthy => '全部通过 · ${totalMs}ms',
      DiagnosisHealth.partial => '部分可用 · $passed/${steps.length} 通过',
      DiagnosisHealth.unavailable => '不可用 · ${steps.length - passed} 项核心失败',
      DiagnosisHealth.unknown => '未检测',
    };
  }

  String? get verifyUrl {
    for (final step in steps) {
      if (!step.ok && step.verifyUrl != null) return step.verifyUrl;
    }
    return null;
  }
}

/// 设备注册时间记录，用于判断会话是否可能过期（超过 7 分钟）。
class DeviceClock {
  static final Map<String, DateTime> _registered = {};

  static void mark(String source) => _registered[source] = DateTime.now();

  static bool stale(String source) {
    final at = _registered[source];
    if (at == null) return false;
    return DateTime.now().difference(at) > const Duration(minutes: 7);
  }

  static String describe(String source, bool registered) {
    final at = _registered[source];
    if (!registered) return '未注册设备（首次使用会现场注册）';
    if (at == null) return '设备已就绪 · 注册时间未知';
    final age = DateTime.now().difference(at).inSeconds;
    final ageText = age > 3600
        ? '${age ~/ 3600} 小时前'
        : age > 60
        ? '${age ~/ 60} 分钟前'
        : '$age 秒前';
    return '设备已就绪 · 注册于$ageText'
        + (stale(source) ? ' · ⚠️ 超过 7 分钟，取流可能被软拒' : ' · 会话新鲜');
  }
}

/// 诊断探测器：注入 [AppRepository]，串行执行，全程只读不改动片源能力。
class SourceDiagnostics {
  SourceDiagnostics(this.repository, {this.version = ''});

  final AppRepository repository;
  final String version;
  static const int _throughputBytes = 512 * 1024;
  static const Duration _timeout = Duration(seconds: 15);

  /// 判断源采用的探测模式。核心主站=深度A，第二主站=深度B，其余=标准。
  static DiagnosisMode modeOf(SourceSite site) {
    if (site.id == hongguoSourceId) return DiagnosisMode.deepA;
    if (site.id == 'huangguo' || site.id == 'huangdou') {
      return DiagnosisMode.deepB;
    }
    return DiagnosisMode.standard;
  }

  /// 把任意异常归一化成带分类的诊断错误。
  static DiagnosisFailure normalize(Object error) {
    if (error is DiagnosisFailure) return error;
    if (error is AppFailure) {
      final code = error.code;
      final message = error.message;
      // 人机验证 / Cloudflare 拦截：附验证链接（本项目无独立验证页，链接指向片源官网首页）。
      if (code == 'source_blocked' ||
          code == 'source_login' ||
          message.contains('人机') ||
          message.contains('验证') ||
          message.contains('Cloudflare') ||
          message.contains('captcha')) {
        return DiagnosisFailure(
          message,
          kind: DiagnosisErrorKind.upstream,
          verifyUrl: _verifyUrlFor(message),
        );
      }
      if (message.contains('不支持') ||
          message.contains('暂未') ||
          code == 'unsupported') {
        return DiagnosisFailure(message, kind: DiagnosisErrorKind.unsupported);
      }
      if (message.contains('参数') ||
          message.contains('无效') ||
          message.contains('必填') ||
          code == 'parameter') {
        return DiagnosisFailure(message, kind: DiagnosisErrorKind.parameter);
      }
      return DiagnosisFailure(message, kind: DiagnosisErrorKind.upstream);
    }
    final text = error.toString();
    if (text.contains('SocketException') ||
        text.contains('TimeoutException') ||
        text.contains('HandshakeException') ||
        text.contains('ClientException')) {
      return DiagnosisFailure(text, kind: DiagnosisErrorKind.upstream);
    }
    return DiagnosisFailure(text, kind: DiagnosisErrorKind.parameter);
  }

  /// 从错误信息里尽量解析出可打开的验证链接；解析不到返回 null。
  static String? _verifyUrlFor(String message) {
    final match = RegExp(r'https?://[^\s，。、]+').firstMatch(message);
    return match?.group(0);
  }

  /// 计时执行一步，成功/失败都产出 [DiagnosisStep]。
  static Future<DiagnosisStep> timed(
    String name,
    Future<String> Function() operation, {
    Duration? timeout,
    bool essential = true,
  }) async {
    final sw = Stopwatch()..start();
    try {
      final info = timeout == null
          ? await operation()
          : await operation().timeout(timeout);
      sw.stop();
      return DiagnosisStep(
        name: name,
        ok: true,
        ms: sw.elapsedMilliseconds,
        info: info,
        essential: essential,
      );
    } catch (error) {
      sw.stop();
      // 快速检测设了短超时时，把 TimeoutException 显示成可读文案。
      final effective = timeout != null && error is TimeoutException
          ? DiagnosisFailure('连接超时（${timeout.inSeconds} 秒无响应）')
          : normalize(error);
      final failure = effective;
      return DiagnosisStep(
        name: name,
        ok: false,
        ms: sw.elapsedMilliseconds,
        info: '${failure.kind.label}：${failure.message}',
        kind: failure.kind,
        verifyUrl: failure.verifyUrl,
        essential: essential,
      );
    }
  }

  /// 对单个源执行完整探测；上一步拿不到数据时提前结束该源。
  Future<DiagnosisResult> probe(SourceSite site) async {
    final mode = modeOf(site);
    switch (mode) {
      case DiagnosisMode.deepA:
        return _probeDeep(site, mode, withSessionAndPaging: true);
      case DiagnosisMode.deepB:
        return _probeDeep(site, mode, withSessionAndPaging: false);
      case DiagnosisMode.standard:
        return _probeStandard(site);
    }
  }

  /// 快速检测单源超时：无网络/卡死的源在此时间内失败，避免拖慢整批。
  static const Duration quickTimeout = Duration(seconds: 6);

  /// 统一取剧入口：先试最稳的「分类首页」（前 3 个分类），任一有数据即用；
  /// 再退到「通用词搜索」；最后试「推荐流」。三入口都不依赖冷门关键词命中，
  /// 避免旧版用 'a' 当搜索词导致大量好源被误判。快速检测与标准检测共用此入口。
  ///
  /// 推荐流兜底专治「单频道搬运型」源（如戏说台湾·B站）：这类源的 catalog 依赖
  /// 上游接口偶发返回空、search 只是频道内标题过滤（通用词命中率为 0），
  /// 但 recommendations（无限刷流）才是它真正能出数据的路径。诊断不测这条就会
  /// 出现「刷剧正常、检测判死」的割裂。
  Future<({CatalogPage page, String source})> _pickProbePage(
    SourceSite site, {
    String query = '短剧',
  }) async {
    final errors = <String>[];

    // 入口一（主）：分类首页。列表页通常公开且稳定，不依赖关键词。
    try {
      final categories = await repository.categories(site.id);
      for (final category in categories.take(3)) {
        final page = await repository.catalog(
          site.id,
          category: category.id,
          page: 1,
          force: true,
        );
        if (page.items.isNotEmpty) {
          return (page: page, source: '分类「${category.name}」${page.items.length} 条');
        }
      }
      errors.add('分类列表 0 条');
    } catch (error) {
      errors.add('分类：${normalize(error).message}');
    }

    // 入口二（兜底）：通用中文词搜索，覆盖分类入口缺失/受限的源。
    try {
      final page = await repository.catalog(
        site.id,
        query: query,
        page: 1,
        force: true,
      );
      if (page.items.isNotEmpty) {
        return (page: page, source: '搜索 ${page.items.length} 条');
      }
      errors.add('搜索 0 条');
    } catch (error) {
      errors.add('搜索：${normalize(error).message}');
    }

    // 入口三（兜底）：推荐流 home_feed。单频道搬运源靠它出数据，
    // 也是用户实际刷剧走的路径——任一入口有数据即判可用。
    try {
      const genre = 'home_feed';
      final page = await repository.recommendations(site.id, genre, force: true);
      if (page.items.isNotEmpty) {
        return (page: page, source: '推荐流 ${page.items.length} 条');
      }
      errors.add('推荐流 0 条');
    } catch (error) {
      errors.add('推荐流：${normalize(error).message}');
    }

    throw DiagnosisFailure(errors.join('；'));
  }

  /// 快速探测：判断源能否取到列表数据，秒级出结果。
  Future<DiagnosisResult> quickProbe(SourceSite site) async {
    final step = await timed('列表 / 搜索', () async {
      final picked = await _pickProbePage(site);
      return picked.source;
    }, timeout: quickTimeout);
    return DiagnosisResult(
      steps: [step],
      done: true,
      mode: DiagnosisMode.standard,
      source: DiagnosisSource.quick,
    );
  }

  /// 搜索：返回首页结果；搜索 0 条时兜底到分类首页，避免好源被误判。
  /// search 失败时按 standard 约定会终止。
  Future<CatalogPage> _search(SourceSite site) async {
    final page = await repository.catalog(
      site.id,
      query: '爱情',
      page: 1,
      force: true,
    );
    if (page.items.isNotEmpty) return page;
    return (await _pickProbePage(site)).page;
  }

  /// 详情 + 取首集，返回 null 时调用方提前结束。
  Future<DramaDetail?> _detail(Drama first) async {
    try {
      return await repository.detail(first);
    } catch (_) {
      rethrow;
    }
  }

  /// 深度探测（核心主站 A / 第二主站 B）。
  /// A 比 B 多「会话/设备」「搜索分页」两步。
  Future<DiagnosisResult> _probeDeep(
    SourceSite site,
    DiagnosisMode mode, {
    required bool withSessionAndPaging,
  }) async {
    final steps = <DiagnosisStep>[];

    if (withSessionAndPaging) {
      steps.add(
        await timed('会话 / 设备', () async {
          final registered = site.devices
              ? await repository.sourceDevices(site.id)
              : true;
          if (registered) DeviceClock.mark(site.id);
          return DeviceClock.describe(site.id, registered);
        }, essential: false),
      );
    }

    CatalogPage? page;
    Drama? first;
    steps.add(
      await timed('搜索', () async {
        page = await _search(site);
        first = page!.items.isEmpty ? null : page!.items.first;
        if (first == null) throw DiagnosisFailure('返回 0 条结果');
        return '${page!.items.length} 条' + (page!.hasMore ? ' · 有下一页' : '');
      }),
    );
    if (first == null) {
      return DiagnosisResult(steps: steps, done: true, mode: mode);
    }

    if (withSessionAndPaging) {
      steps.add(
        await timed('搜索分页', () async {
          if (!(page?.hasMore ?? false)) return '单页结果，跳过';
          final next = await repository.catalog(
            site.id,
            query: '爱情',
            page: 2,
            force: true,
          );
          return '第 2 页 ${next.items.length} 条'
              + (next.hasMore ? ' · 仍有更多' : '');
        }, essential: false),
      );
    }

    DramaDetail? detail;
    steps.add(
      await timed('剧集详情', () async {
        detail = await _detail(first!);
        if (detail!.episodes.isEmpty) {
          throw DiagnosisFailure('没有分集');
        }
        return '《${detail!.drama.title}》· ${detail!.episodes.length} 集';
      }),
    );
    if (detail == null || detail!.episodes.isEmpty) {
      return DiagnosisResult(steps: steps, done: true, mode: mode);
    }

    final episode = detail!.episodes.first;
    PlaybackPlan? plan;
    steps.add(
      await timed('播放解析', () async {
        plan = await repository.resolve(first!, episode);
        if (plan!.url.isEmpty) throw DiagnosisFailure('解析结果没有可用流地址');
        final encrypted = plan!.decryptionKey.isNotEmpty;
        final routes = plan!.routeCount > 1 ? ' · ${plan!.routeCount} 条线路' : '';
        return '1 条流 · ${plan!.qualities.length} 档画质'
            ' · ${encrypted ? '加密' : '明文'}$routes';
      }),
    );
    if (plan == null || plan!.url.isEmpty) {
      return DiagnosisResult(steps: steps, done: true, mode: mode);
    }

    steps.add(
      await timed('流参数', () async {
        final parts = <String>[];
        parts.add(plan!.url.isEmpty ? '地址为空' : plan!.url);
        if (plan!.qualities.isNotEmpty) {
          parts.add('画质档 ${plan!.qualities.join('/')}');
        }
        parts.add(plan!.decryptionKey.isEmpty ? '未加密' : '加密');
        parts.add('线路 ${plan!.routeIndex + 1}/${plan!.routeCount}');
        if (DeviceClock.stale(site.id)) parts.add('⚠️ 会话可能过期');
        return parts.join(' · ');
      }, essential: false),
    );

    steps.add(
      await timed('取流吞吐（前 512 KB）', () async {
        return measureThroughput(plan!);
      }),
    );

    steps.add(
      await timed('榜单', () async {
        final boards = await repository.rankingBoards();
        final own = boards.where((b) => b.source == site.id).toList();
        if (own.isEmpty) throw DiagnosisFailure('该源没有可用榜单');
        final ranking = await repository.rankings(own.first);
        return '${own.first.name} ${ranking.items.length} 条';
      }, essential: false),
    );

    return DiagnosisResult(steps: steps, done: true, mode: mode);
  }

  /// 标准探测：搜索/列表 → 详情 → 播放解析 → 媒体可达。
  Future<DiagnosisResult> _probeStandard(SourceSite site) async {
    final steps = <DiagnosisStep>[];
    Drama? first;
    steps.add(
      await timed('搜索 / 列表', () async {
        // 与快速检测共用同一取剧入口：分类首页优先 + 通用词兜底，
        // 不再用 'a' 当搜索词（会误判大量好源为 0 条）。
        final picked = await _pickProbePage(site);
        first = picked.page.items.first;
        return picked.source;
      }),
    );
    if (first == null) {
      return DiagnosisResult(steps: steps, done: true);
    }

    DramaDetail? detail;
    steps.add(
      await timed('详情', () async {
        detail = await _detail(first!);
        if (detail!.episodes.isEmpty) throw DiagnosisFailure('没有分集');
        return '《${detail!.drama.title}》共 ${detail!.episodes.length} 集';
      }),
    );
    if (detail == null || detail!.episodes.isEmpty) {
      return DiagnosisResult(steps: steps, done: true);
    }

    PlaybackPlan? plan;
    steps.add(
      await timed('播放解析', () async {
        plan = await repository.resolve(first!, detail!.episodes.first);
        if (plan!.url.isEmpty) throw DiagnosisFailure('没有可用流');
        return '1 条流 · ${plan!.qualities.length} 档画质'
            ' · ${plan!.decryptionKey.isEmpty ? '明文' : '加密'}';
      }),
    );
    if (plan == null || plan!.url.isEmpty) {
      return DiagnosisResult(steps: steps, done: true);
    }

    steps.add(
      await timed('媒体可达', () async {
        return checkReachable(plan!);
      }),
    );

    return DiagnosisResult(steps: steps, done: true);
  }

  /// 取流吞吐：Range 只读前 512KB 即断开，输出 HTTP状态·KB·首字节ms·Mbps。
  Future<String> measureThroughput(PlaybackPlan plan) async {
    final uri = Uri.tryParse(plan.url);
    if (uri == null ||
        (uri.scheme != 'http' && uri.scheme != 'https')) {
      throw DiagnosisFailure('流地址无效');
    }
    final sw = Stopwatch()..start();
    final client = HttpClient()..connectionTimeout = _timeout;
    int firstByteMs = -1;
    int received = 0;
    int status = 0;
    try {
      final request = await client.getUrl(uri).timeout(_timeout);
      request.headers.set('Range', 'bytes=0-${_throughputBytes - 1}');
      plan.headers.forEach((key, value) {
        if (key.toLowerCase() == 'range') return;
        try {
          request.headers.set(key, value);
        } catch (_) {}
      });
      final response = await request.close().timeout(_timeout);
      status = response.statusCode;
      if (status < 200 || status >= 400) {
        throw DiagnosisFailure('HTTP $status', kind: DiagnosisErrorKind.upstream);
      }
      await for (final chunk in response.timeout(_timeout)) {
        if (firstByteMs < 0) firstByteMs = sw.elapsedMilliseconds;
        received += chunk.length;
        if (received >= _throughputBytes) break;
      }
    } on TimeoutException {
      throw DiagnosisFailure('取流超时（15 秒）');
    } on SocketException catch (error) {
      throw DiagnosisFailure('连接失败：${error.message}');
    } finally {
      client.close(force: true);
    }
    sw.stop();
    if (received <= 0) throw DiagnosisFailure('连接成功但没有数据');
    final seconds = (sw.elapsedMicroseconds > 0 ? sw.elapsedMicroseconds : 1) /
        1_000_000;
    final mbps = received * 8 / seconds / 1_000_000;
    return 'HTTP $status · ${(received / 1024).toStringAsFixed(0)} KB'
        ' · 首字节 ${firstByteMs < 0 ? 0 : firstByteMs} ms'
        ' · ${mbps.toStringAsFixed(1)} Mbps';
  }

  /// 媒体可达：只读少量字节，要求 HTTP 200-399。
  Future<String> checkReachable(PlaybackPlan plan) async {
    final uri = Uri.tryParse(plan.url);
    if (uri == null ||
        (uri.scheme != 'http' && uri.scheme != 'https')) {
      throw DiagnosisFailure('媒体地址无效');
    }
    final client = HttpClient()..connectionTimeout = _timeout;
    int status = 0;
    int received = 0;
    try {
      final request = await client.getUrl(uri).timeout(_timeout);
      plan.headers.forEach((key, value) {
        try {
          request.headers.set(key, value);
        } catch (_) {}
      });
      final response = await request.close().timeout(_timeout);
      status = response.statusCode;
      if (status < 200 || status >= 400) {
        throw DiagnosisFailure('HTTP $status', kind: DiagnosisErrorKind.upstream);
      }
      await for (final chunk in response.timeout(_timeout)) {
        received += chunk.length;
        if (received >= 4096) break;
      }
    } on TimeoutException {
      throw DiagnosisFailure('连接超时（15 秒）');
    } on SocketException catch (error) {
      throw DiagnosisFailure('连接失败：${error.message}');
    } finally {
      client.close(force: true);
    }
    return 'HTTP $status · 响应 $received 字节';
  }

  /// 生成纯文本报告。
  String report(
    Iterable<MapEntry<SourceSite, DiagnosisResult>> entries,
    DateTime time,
  ) {
    final lines = <String>[
      '数据源诊断报告 · $version',
      '时间：${time.toString().substring(0, 19)}',
      '',
    ];
    for (final entry in entries) {
      final result = entry.value;
      if (!result.done) continue;
      final origin = result.source == DiagnosisSource.quick ? '开始' : '完整';
      lines.add('【${entry.key.name}】${origin}检测 · ${result.health.label} · ${result.summary}');
      for (final step in result.steps) {
        final role = step.essential ? '' : '（参考）';
        lines.add(
          '  ${step.glyph} ${step.name}$role ${step.ms}ms · ${step.info}',
        );
        if (!step.ok && step.kind != null) {
          lines.add('      → ${step.kind!.advice}');
        }
        if (!step.ok && step.verifyUrl != null) {
          lines.add('      → 验证链接：${step.verifyUrl}');
        }
      }
      lines.add('');
    }
    return lines.join('\n');
  }
}
