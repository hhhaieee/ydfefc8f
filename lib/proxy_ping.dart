import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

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

/// 通过指定的代理访问 [target]，测量连通性与往返耗时。
///
/// - HTTP/HTTPS 代理：用 dart:io HttpClient.findProxy，让请求真正经过代理。
/// - SOCKS5 代理：findProxy 不支持 SOCKS5，这里用 Socket 手动完成 RFC 1928
///   握手（含可选用户名/密码认证），建立到检测地址的隧道后发一次 HTTP(S) 请求。
///
/// 测到的都是「连接代理 → 建立隧道/请求 → 拿到响应首部」的端到端耗时。
/// 超时、无效地址或任何异常都视为未连接，并返回可操作的失败原因，不会向外抛出。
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
  final test = Uri.tryParse(target.contains('://') ? target : 'http://$target');
  if (test == null ||
      (test.scheme != 'http' && test.scheme != 'https') ||
      test.host.isEmpty) {
    return const ProxyPingResult(ok: false, message: '检测地址无效');
  }
  if (scheme == 'socks5' || scheme == 'socks5h') {
    return _pingSocks5(proxy, test, timeout);
  }
  if (scheme != 'http' && scheme != 'https') {
    return const ProxyPingResult(
      ok: false,
      message: '仅支持 HTTP/HTTPS/SOCKS5 代理测速',
    );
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
    return _socketFailure(e);
  } on HttpException catch (e) {
    return ProxyPingResult(ok: false, message: '响应异常：${e.message}');
  } catch (e) {
    return ProxyPingResult(ok: false, message: '检测失败：${e.toString()}');
  } finally {
    client.close();
  }
}

ProxyPingResult _socketFailure(SocketException e) {
  final detail = e.message.toLowerCase();
  if (detail.contains('failed host lookup') ||
      detail.contains('name or service')) {
    return const ProxyPingResult(ok: false, message: '代理地址无法解析');
  }
  if (detail.contains('connection refused') || detail.contains('refused')) {
    return const ProxyPingResult(ok: false, message: '代理端口拒绝连接');
  }
  if (detail.contains('network is unreachable') ||
      detail.contains('host unreachable')) {
    return const ProxyPingResult(ok: false, message: '网络不可达');
  }
  return ProxyPingResult(ok: false, message: '代理连接失败：${e.message}');
}

/// SOCKS5 协议层错误（握手/认证/CONNECT 被拒或响应异常）。
class _Socks5Failure implements Exception {
  const _Socks5Failure(this.message);
  final String message;

  @override
  String toString() => message;
}

/// 通过 SOCKS5 代理测速：先与代理握手并 CONNECT 检测地址，再沿隧道发一次
/// HTTP（https 检测地址则升级 TLS）请求，收到响应即视为连通。
Future<ProxyPingResult> _pingSocks5(
  Uri proxy,
  Uri target,
  Duration timeout,
) async {
  final stopwatch = Stopwatch()..start();
  Socket? active;
  try {
    await _socks5Exchange(proxy, target, (socket) => active = socket)
        .timeout(timeout);
    stopwatch.stop();
    return ProxyPingResult(ok: true, latencyMs: stopwatch.elapsedMilliseconds);
  } on TimeoutException {
    active?.destroy();
    return const ProxyPingResult(
      ok: false,
      message: '连接超时（代理不可达或目标无响应）',
    );
  } on _Socks5Failure catch (failure) {
    active?.destroy();
    return ProxyPingResult(ok: false, message: failure.message);
  } on SocketException catch (e) {
    active?.destroy();
    return _socketFailure(e);
  } on HandshakeException catch (e) {
    active?.destroy();
    return ProxyPingResult(ok: false, message: 'TLS 握手失败：${e.message}');
  } catch (e) {
    active?.destroy();
    return ProxyPingResult(ok: false, message: '检测失败：${e.toString()}');
  }
}

/// 完成 SOCKS5 握手 + CONNECT + 一次 HTTP(S) 请求，成功时正常返回。
///
/// [onSocket] 用于把当前活跃 Socket 告知调用方，以便整体超时/出错时统一销毁。
Future<void> _socks5Exchange(
  Uri proxy,
  Uri target,
  void Function(Socket socket) onSocket,
) async {
  final proxyPort = proxy.hasPort ? proxy.port : 1080;
  final socket = await Socket.connect(
    proxy.host,
    proxyPort,
    timeout: const Duration(seconds: 8),
  );
  onSocket(socket);
  final reader = _SocketReader(socket);

  // 解析代理地址里可选的账号密码（socks5://user:pass@host:port）。
  var username = '';
  var password = '';
  final userInfo = proxy.userInfo;
  if (userInfo.isNotEmpty) {
    final separator = userInfo.indexOf(':');
    if (separator < 0) {
      username = Uri.decodeComponent(userInfo);
    } else {
      username = Uri.decodeComponent(userInfo.substring(0, separator));
      password = Uri.decodeComponent(userInfo.substring(separator + 1));
    }
  }
  final hasCredentials = username.isNotEmpty || password.isNotEmpty;

  // 1. 协商认证方式：支持「无认证」和「用户名/密码」两种。
  final methods = <int>[0x00, if (hasCredentials) 0x02];
  socket.add([0x05, methods.length, ...methods]);
  await socket.flush();
  final greeting = await reader.read(2);
  if (greeting[0] != 0x05) {
    throw const _Socks5Failure('SOCKS5 握手异常（代理响应无效）');
  }
  final method = greeting[1];
  if (method == 0xFF) {
    throw _Socks5Failure(
      hasCredentials ? 'SOCKS5 代理不接受该认证方式' : 'SOCKS5 代理需要身份认证',
    );
  }
  if (method == 0x02) {
    if (!hasCredentials) {
      throw const _Socks5Failure('SOCKS5 代理需要账号密码认证');
    }
    final userBytes = utf8.encode(username);
    final passBytes = utf8.encode(password);
    if (userBytes.length > 255 || passBytes.length > 255) {
      throw const _Socks5Failure('SOCKS5 账号或密码过长');
    }
    socket.add([
      0x01,
      userBytes.length,
      ...userBytes,
      passBytes.length,
      ...passBytes,
    ]);
    await socket.flush();
    final authReply = await reader.read(2);
    if (authReply[1] != 0x00) {
      throw const _Socks5Failure('SOCKS5 认证失败（账号或密码错误）');
    }
  } else if (method != 0x00) {
    throw const _Socks5Failure('SOCKS5 代理要求不支持的认证方式');
  }

  // 2. CONNECT 检测地址。域名直接交给代理解析，与 Go 层 socks5 的行为一致。
  final targetPort = target.hasPort
      ? target.port
      : (target.scheme == 'https' ? 443 : 80);
  socket.add([
    0x05,
    0x01,
    0x00,
    ..._socks5Address(target.host),
    (targetPort >> 8) & 0xFF,
    targetPort & 0xFF,
  ]);
  await socket.flush();
  final replyHead = await reader.read(4);
  if (replyHead[0] != 0x05) {
    throw const _Socks5Failure('SOCKS5 响应无效');
  }
  final replyCode = replyHead[1];
  if (replyCode != 0x00) {
    throw _Socks5Failure(_socks5ReplyMessage(replyCode));
  }
  // 吃掉响应里绑定的地址和端口，避免残留字节污染后续 TLS/HTTP 读取。
  switch (replyHead[3]) {
    case 0x01:
      await reader.read(4 + 2);
      break;
    case 0x04:
      await reader.read(16 + 2);
      break;
    case 0x03:
      final length = (await reader.read(1))[0];
      await reader.read(length + 2);
      break;
    default:
      throw const _Socks5Failure('SOCKS5 响应地址类型无效');
  }

  // 3. 沿隧道发一次 HTTP(S) 请求，收到合法 HTTP 响应首部即视为连通。
  final defaultPort = target.scheme == 'https' ? 443 : 80;
  final hostHeader = target.hasPort && targetPort != defaultPort
      ? '${target.host}:$targetPort'
      : target.host;
  final path = target.path.isEmpty ? '/' : target.path;
  final request = utf8.encode(
    'GET $path${target.hasQuery ? '?${target.query}' : ''} HTTP/1.1\r\n'
    'Host: $hostHeader\r\n'
    'User-Agent: duanju-proxy-ping\r\n'
    'Connection: close\r\n'
    '\r\n',
  );
  if (target.scheme == 'https') {
    // 握手完成后升级 TLS（证书按目标域名正常校验）。
    final secure = await SecureSocket.secure(socket, host: target.host);
    onSocket(secure);
    secure.add(request);
    await secure.flush();
    final secureReader = _SocketReader(secure);
    final head = await secureReader.read(5);
    if (!_isHttpResponseHead(head)) {
      throw const _Socks5Failure('代理已连接，但返回的不是 HTTP 响应');
    }
    secure.destroy();
    return;
  }
  socket.add(request);
  await socket.flush();
  final head = await reader.read(5);
  if (!_isHttpResponseHead(head)) {
    throw const _Socks5Failure('代理已连接，但返回的不是 HTTP 响应');
  }
  socket.destroy();
}

/// 按需从流中精确读取指定字节数；多读到的内容留在缓冲里供下次读取。
class _SocketReader {
  _SocketReader(Stream<Uint8List> stream)
      : _iterator = StreamIterator<Uint8List>(stream);

  final StreamIterator<Uint8List> _iterator;
  final List<int> _pending = [];

  Future<List<int>> read(int count) async {
    while (_pending.length < count) {
      if (!await _iterator.moveNext()) {
        throw const _Socks5Failure('代理连接已关闭，未返回数据');
      }
      _pending.addAll(_iterator.current);
    }
    final result = _pending.sublist(0, count);
    _pending.removeRange(0, count);
    return result;
  }
}

bool _isHttpResponseHead(List<int> bytes) =>
    bytes.length >= 5 &&
    bytes[0] == 0x48 && // H
    bytes[1] == 0x54 && // T
    bytes[2] == 0x54 && // T
    bytes[3] == 0x50 && // P
    bytes[4] == 0x2F; // /

List<int> _socks5Address(String host) {
  final address = InternetAddress.tryParse(host);
  if (address != null) {
    final raw = address.rawAddress;
    return [address.type == InternetAddressType.IPv6 ? 0x04 : 0x01, ...raw];
  }
  final bytes = utf8.encode(host);
  if (bytes.isEmpty || bytes.length > 255) {
    throw const _Socks5Failure('检测地址无效');
  }
  return [0x03, bytes.length, ...bytes];
}

String _socks5ReplyMessage(int code) {
  switch (code) {
    case 0x01:
      return 'SOCKS5 代理服务器错误';
    case 0x02:
      return 'SOCKS5 代理规则不允许连接检测地址';
    case 0x03:
      return 'SOCKS5 代理网络不可达';
    case 0x04:
      return 'SOCKS5 代理无法连接检测地址';
    case 0x05:
      return '检测地址连接被拒绝';
    case 0x06:
      return 'SOCKS5 连接已过期';
    case 0x07:
      return 'SOCKS5 代理不支持该命令';
    case 0x08:
      return 'SOCKS5 代理不支持该地址类型';
    default:
      return 'SOCKS5 连接失败（错误码 $code）';
  }
}
