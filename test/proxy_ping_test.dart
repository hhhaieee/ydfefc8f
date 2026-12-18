import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:duanju_app/proxy_ping.dart';
import 'package:flutter_test/flutter_test.dart';

/// 本地假 SOCKS5 代理：按 RFC 1928 完成握手/CONNECT，随后返回一个固定 HTTP 响应。
class _FakeSocks5Server {
  _FakeSocks5Server({
    this.username = '',
    this.password = '',
    this.connectReply = 0x00,
  });

  final String username;
  final String password;
  final int connectReply;

  ServerSocket? _server;
  final List<Map<String, Object?>> connects = [];
  final List<String> requests = [];

  int get port => _server!.port;

  Future<void> start() async {
    _server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    _server!.listen(_handle);
  }

  Future<void> close() async {
    await _server?.close();
  }

  Future<void> _handle(Socket socket) async {
    final iterator = StreamIterator<Uint8List>(socket);
    final pending = <int>[];
    Future<List<int>> read(int count) async {
      while (pending.length < count) {
        if (!await iterator.moveNext()) throw StateError('closed');
        pending.addAll(iterator.current);
      }
      final result = pending.sublist(0, count);
      pending.removeRange(0, count);
      return result;
    }

    try {
      final greeting = await read(2);
      final methods = await read(greeting[1]);
      final needAuth = username.isNotEmpty || password.isNotEmpty;
      if (needAuth) {
        if (!methods.contains(0x02)) {
          socket.add([0x05, 0xFF]);
          await socket.flush();
          socket.destroy();
          return;
        }
        socket.add([0x05, 0x02]);
        await socket.flush();
        final authHead = await read(2);
        final user = utf8.decode(await read(authHead[1]));
        final passLength = (await read(1))[0];
        final pass = utf8.decode(await read(passLength));
        final ok = user == username && pass == password;
        socket.add([0x01, ok ? 0x00 : 0x01]);
        await socket.flush();
        if (!ok) {
          socket.destroy();
          return;
        }
      } else {
        socket.add([0x05, 0x00]);
        await socket.flush();
      }

      final header = await read(4);
      final atyp = header[3];
      String host;
      if (atyp == 0x03) {
        final length = (await read(1))[0];
        host = utf8.decode(await read(length));
      } else if (atyp == 0x01) {
        host = (await read(4)).join('.');
      } else {
        host = (await read(16)).join('.');
      }
      final portBytes = await read(2);
      final targetPort = (portBytes[0] << 8) | portBytes[1];
      connects.add({'host': host, 'port': targetPort});
      socket.add([0x05, connectReply, 0x00, 0x01, 0, 0, 0, 0, 0, 0]);
      await socket.flush();
      if (connectReply != 0x00) {
        socket.destroy();
        return;
      }

      final request = <int>[];
      while (true) {
        request.add((await read(1))[0]);
        if (request.length >= 4 &&
            request[request.length - 4] == 0x0D &&
            request[request.length - 3] == 0x0A &&
            request[request.length - 2] == 0x0D &&
            request[request.length - 1] == 0x0A) {
          break;
        }
      }
      requests.add(utf8.decode(request, allowMalformed: true));
      socket.add(
        utf8.encode('HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n'),
      );
      await socket.flush();
      socket.destroy();
    } catch (_) {
      socket.destroy();
    }
  }
}

void main() {
  group('SOCKS5 代理测速', () {
    test('无认证代理连接成功并返回延迟', () async {
      final server = _FakeSocks5Server();
      await server.start();
      addTearDown(server.close);

      final result = await pingThroughProxy(
        proxyUrl: 'socks5://127.0.0.1:${server.port}',
        target: 'http://example.com/generate_204',
        timeout: const Duration(seconds: 5),
      );

      expect(result.ok, isTrue, reason: result.message);
      expect(result.latencyMs, isNotNull);
      expect(result.latencyLabel, endsWith('毫秒'));
      expect(server.connects.single['host'], 'example.com');
      expect(server.connects.single['port'], 80);
      expect(
        server.requests.single,
        contains('GET /generate_204 HTTP/1.1'),
      );
      expect(server.requests.single, contains('Host: example.com'));
    });

    test('socks5h 可用，自定义端口与查询参数原样传给目标', () async {
      final server = _FakeSocks5Server();
      await server.start();
      addTearDown(server.close);

      final result = await pingThroughProxy(
        proxyUrl: 'socks5h://127.0.0.1:${server.port}',
        target: 'http://example.com:8080/path?q=1',
        timeout: const Duration(seconds: 5),
      );

      expect(result.ok, isTrue, reason: result.message);
      expect(server.connects.single['port'], 8080);
      expect(
        server.requests.single,
        contains('GET /path?q=1 HTTP/1.1'),
      );
      expect(
        server.requests.single,
        contains('Host: example.com:8080'),
      );
    });

    test('带用户名密码的代理认证成功后连通', () async {
      final server = _FakeSocks5Server(username: 'alice', password: 's3cret');
      await server.start();
      addTearDown(server.close);

      final result = await pingThroughProxy(
        proxyUrl: 'socks5://alice:s3cret@127.0.0.1:${server.port}',
        target: 'http://example.com/generate_204',
        timeout: const Duration(seconds: 5),
      );

      expect(result.ok, isTrue, reason: result.message);
      expect(result.latencyMs, isNotNull);
    });

    test('用户名或密码错误时提示认证失败', () async {
      final server = _FakeSocks5Server(username: 'alice', password: 's3cret');
      await server.start();
      addTearDown(server.close);

      final result = await pingThroughProxy(
        proxyUrl: 'socks5://alice:wrong@127.0.0.1:${server.port}',
        target: 'http://example.com/generate_204',
        timeout: const Duration(seconds: 5),
      );

      expect(result.ok, isFalse);
      expect(result.message, contains('SOCKS5 认证失败'));
    });

    test('代理未配置认证但客户端带了账号密码时仍可用', () async {
      final server = _FakeSocks5Server();
      await server.start();
      addTearDown(server.close);

      final result = await pingThroughProxy(
        proxyUrl: 'socks5://alice:s3cret@127.0.0.1:${server.port}',
        target: 'http://example.com/generate_204',
        timeout: const Duration(seconds: 5),
      );

      expect(result.ok, isTrue, reason: result.message);
    });

    test('代理拒绝 CONNECT 时返回可读原因', () async {
      final server = _FakeSocks5Server(connectReply: 0x05);
      await server.start();
      addTearDown(server.close);

      final result = await pingThroughProxy(
        proxyUrl: 'socks5://127.0.0.1:${server.port}',
        target: 'http://example.com/generate_204',
        timeout: const Duration(seconds: 5),
      );

      expect(result.ok, isFalse);
      expect(result.message, contains('连接被拒绝'));
    });

    test('代理端口不可达时提示拒绝连接', () async {
      final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final closedPort = probe.port;
      await probe.close();

      final result = await pingThroughProxy(
        proxyUrl: 'socks5://127.0.0.1:$closedPort',
        target: 'http://example.com/generate_204',
        timeout: const Duration(seconds: 5),
      );

      expect(result.ok, isFalse);
      expect(result.message, isNotEmpty);
    });
  });
}
