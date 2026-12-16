import 'dart:async';
import 'dart:io';

/// 一次代理连通性检测的结果。
class ProxyPingResult {
  const ProxyPingResult({
    required this.ok,
    this.latencyMs,
    this.message = '',
  });
  final bool ok;
  final int? latencyMs;
  final String message;

  /// 供设置页展示：已连接时返回「309 毫秒」形式，否则为空。
  String get latencyLabel =>
      ok && latencyMs != null ? '$latencyMs 毫秒' : '';
}

/// 通过指定的 HTTP/HTTPS 代理访问 [target]，测量连通性与往返耗时。
///
/// 仅支持 http 代理（dart:io HttpClient.findProxy 的限制）；url 省略协议时按
/// http 处理。超时、无效地址或任何异常都视为未连接，不会向外抛出。
Future<ProxyPingResult> pingThroughProxy({
  required String proxyUrl,
  required String target,
  Duration timeout = const Duration(seconds: 8),
}) async {
  final proxy = Uri.tryParse(proxyUrl);
  if (proxy == null || proxy.scheme != 'http' || proxy.host.isEmpty) {
    return const ProxyPingResult(ok: false, message: '检测仅支持 HTTP 代理');
  }
  final test = Uri.tryParse(target.contains('://') ? target : 'http://$target');
  if (test == null ||
      (test.scheme != 'http' && test.scheme != 'https') ||
      test.host.isEmpty) {
    return const ProxyPingResult(ok: false, message: '检测地址无效');
  }

  final port = proxy.hasPort ? proxy.port : 80;
  final client = HttpClient();
  client.findProxy = (_) => 'PROXY ${proxy.host}:$port';
  final stopwatch = Stopwatch()..start();
  try {
    final request = await client.getUrl(test);
    request.headers.set(HttpHeaders.userAgentHeader, 'duanju-proxy-ping');
    final response = await request.close().timeout(timeout);
    await response.drain<List<int>>().timeout(timeout);
    stopwatch.stop();
    return ProxyPingResult(ok: true, latencyMs: stopwatch.elapsedMilliseconds);
  } on TimeoutException {
    return const ProxyPingResult(ok: false, message: '连接超时');
  } catch (_) {
    return const ProxyPingResult(ok: false, message: '连接失败');
  } finally {
    client.close();
  }
}
