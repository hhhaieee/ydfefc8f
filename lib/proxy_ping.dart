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
  String get latencyLabel => ok && latencyMs != null ? '$latencyMs 毫秒' : '';
}

/// 通过指定的 HTTP 代理访问 [target]，测量连通性与往返耗时。
///
/// 底层用 dart:io HttpClient.findProxy 让请求真正经过代理（已验证会走代理），
/// 因此这里测到的就是「通过当前代理能否访问检测地址」。超时、无效地址或任何
/// 异常都视为未连接，并返回可操作的失败原因，不会向外抛出。
Future<ProxyPingResult> pingThroughProxy({
  required String proxyUrl,
  required String target,
  Duration timeout = const Duration(seconds: 12),
}) async {
  final proxy = Uri.tryParse(proxyUrl);
  if (proxy == null || proxy.host.isEmpty) {
    return const ProxyPingResult(ok: false, message: '代理地址无效');
  }
  final scheme = proxy.scheme.toLowerCase();
  // dart:io 的 findProxy 只能走 HTTP 代理；SOCKS5 需原生层支持，测速层给出明确提示。
  if (scheme == 'socks5' || scheme == 'socks5h') {
    return const ProxyPingResult(ok: false, message: 'SOCKS5 代理暂不支持测速');
  }
  if (scheme != 'http' && scheme != 'https') {
    return const ProxyPingResult(ok: false, message: '仅支持 HTTP/HTTPS 代理测速');
  }

  final test = Uri.tryParse(target.contains('://') ? target : 'http://$target');
  if (test == null ||
      (test.scheme != 'http' && test.scheme != 'https') ||
      test.host.isEmpty) {
    return const ProxyPingResult(ok: false, message: '检测地址无效');
  }

  final port = proxy.hasPort ? proxy.port : (scheme == 'https' ? 443 : 80);
  final client = HttpClient();
  client.findProxy = (_) => 'PROXY ${proxy.host}:$port';
  client.connectionTimeout = const Duration(seconds: 8);
  final stopwatch = Stopwatch()..start();
  try {
    final request = await client.getUrl(test);
    request.headers.set(HttpHeaders.userAgentHeader, 'duanju-proxy-ping');
    final response = await request.close().timeout(timeout);
    // 只要代理成功返回任意 HTTP 状态码（含 204/301/403）都视为连通。
    // 注意：gstatic.com/generate_204 等连通性探测端点返回 204 No Content，
    // 响应体为空。此处必须用 drain<void>()；若写成 drain<List<int>>()，
    // 204 空流会抛 "type 'Null' is not a subtype of type 'List<int>'"，被误判为失败。
    await response.drain<void>().timeout(timeout);
    stopwatch.stop();
    return ProxyPingResult(ok: true, latencyMs: stopwatch.elapsedMilliseconds);
  } on TimeoutException {
    return const ProxyPingResult(
      ok: false,
      message: '连接超时（代理不可达或目标无响应）',
    );
  } on SocketException catch (e) {
    final detail = e.message.toLowerCase();
    if (detail.contains('failed host lookup') || detail.contains('name or service')) {
      return const ProxyPingResult(ok: false, message: '代理地址无法解析');
    }
    if (detail.contains('connection refused') || detail.contains('refused')) {
      return const ProxyPingResult(ok: false, message: '代理端口拒绝连接');
    }
    if (detail.contains('network is unreachable') || detail.contains('host unreachable')) {
      return const ProxyPingResult(ok: false, message: '网络不可达');
    }
    return ProxyPingResult(ok: false, message: '代理连接失败：${e.message}');
  } on HttpException catch (e) {
    return ProxyPingResult(ok: false, message: '响应异常：${e.message}');
  } catch (e) {
    return ProxyPingResult(ok: false, message: '检测失败：${e.toString()}');
  } finally {
    client.close();
  }
}
